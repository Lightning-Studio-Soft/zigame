//! **Time controls in the editor**, through
//! the pane harness with a real mouse and real chords, at 1.0 and 1.75: the
//! Speed chip's menu, Step, Play from here, Restart from the last checkpoint,
//! a pause on error that puts the entity in front of the person, and the
//! recording card's Replay — the `replay` op, the live world untouched.
//!
//! The shell is `ui_dump.Scene` (chat | preview), which ticks the session the
//! way the editor's frame loop does — one `Session.advance(1/60)` per frame —
//! so a harness frame IS a real frame of wall time, and 0.25x is a quarter of
//! the steps per frame here exactly as it is live.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const api = @import("../ops/api.zig");
const ops = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane = @import("preview_pane.zig");
const preview_scene = @import("preview_scene.zig");
const chat_pane = @import("chat_pane.zig");
const engine_tests = @import("../ops/replay_engine_tests.zig");
const Patience = @import("../harness/patience.zig").Patience;
// `blessTagged`: the tagged surface's PNG and the lint over the same frame.
const fixtures = @import("input_sheet_tests.zig");

const Harness = harness_mod.Harness;
const Session = ops.Session;
const Tool = preview_pane.Tool;
const FlyCamera = preview_scene.FlyCamera;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

/// The platform's primary modifier (Cmd on macOS, Ctrl elsewhere), which the
/// editor's chords take, and Ctrl itself, which the chords on ` and F5 keep on
/// a Mac (`shortcuts.keepsControl`).
const ctrl: dvui.enums.Mod = @import("shortcuts.zig").primary_mod;
const ctrl_shift: dvui.enums.Mod = @fromBackingInt(@intCast(@backingInt(ctrl) | @backingInt(dvui.enums.Mod.lshift)));
const control: dvui.enums.Mod = .lcontrol;
const control_shift: dvui.enums.Mod = @fromBackingInt(@intCast(@backingInt(dvui.enums.Mod.lcontrol) | @backingInt(dvui.enums.Mod.lshift)));

const scales = [_]f32{ 1.0, 1.75 };

/// The shell over a template project.
const Shell = struct {
    tmp: std.testing.TmpDir,
    session: *Session,
    scene: *ui_dump.Scene,
    harness: *Harness,

    fn init(harness: *Harness, template: []const u8, git: bool) !*Shell {
        const self = try allocator.create(Shell);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], template, "Time", .{ .git = git });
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
        // The time chords are `.window` rows, claimed before either pane draws.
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

    /// `ZIGAME_RECORD_SHOTS=<folder>`, as `record_flow_tests.zig` has it: the
    /// shell as a PNG. Off by default.
    fn shot(self: *Shell, name: []const u8) !void {
        const folder = std.c.getenv("ZIGAME_RECORD_SHOTS") orelse return;
        const harness = self.harness;
        harness.drawn = true;
        defer harness.drawn = false;
        try self.settle(2);
        const pixels = try harness.readback(allocator);
        defer allocator.free(pixels);
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}@{d:.2}.png", .{ std.mem.span(folder), name, harness.scale });
        try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = harness.width, .height = harness.height }, path);
    }

    fn preview(self: *Shell) *preview_pane.PreviewPane {
        return &self.scene.preview;
    }

    /// Press a tagged widget one frame and release it the next — a person's
    /// click, found by the control's NAME, not by a coordinate.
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

    /// The pointer off every control (the window frame's corner), so a chip's
    /// tooltip is not up over it when the next click comes.
    fn park(self: *Shell) !void {
        try self.harness.open();
        try self.harness.moveTo(2, 2);
        self.draw();
        try self.harness.close();
    }

    /// The Speed chip's menu, open and laid out.
    fn openTimeMenu(self: *Shell) !void {
        try self.clickTag(Tool.speed.tagName().?);
        try expect(self.scene.preview.show_time_menu);
        try self.settle(2);
    }

    /// A chord, from wherever the pointer is (the time controls are `.window`
    /// rows: they work over the chat with the composer focused).
    fn chord(self: *Shell, key: dvui.enums.Key, mod: dvui.enums.Mod) !void {
        try self.harness.open();
        try self.harness.pressKeyMod(key, mod);
        self.draw();
        try self.harness.close();
    }

    fn write(self: *Shell, relative: []const u8, contents: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.session.project.root, relative });
        defer allocator.free(path);
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(std.testing.io, dir);
        try cwd.writeFile(std.testing.io, .{ .sub_path = path, .data = contents });
    }

    fn entity(self: *Shell, name: []const u8) !api.Entity {
        return self.session.findEntityByName(name) orelse error.EntityMissing;
    }

    fn notice(self: *Shell) []const u8 {
        return self.scene.preview.notice[0..self.scene.preview.notice_len];
    }

    /// Findings in the files this feature draws, printed with their lines.
    fn lintFindings(self: *Shell, scale: f32) !usize {
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!preview_pane.ownsSourceFile(finding.src_file) and !chat_pane.ownsSourceFile(finding.src_file)) continue;
            std.debug.print("time controls lint @{d}: {s}:{d}: {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        return ours;
    }
};

const Opened = struct { harness: *Harness, shell: *Shell };

/// The window every test opens, in LOGICAL pixels (physical = this × scale):
/// wide enough for the whole tool bar at both scales.
const logical_width: f32 = 1400;
const logical_height: f32 = 860;

fn open(scale: f32, template: []const u8, git: bool) !Opened {
    return openSized(scale, @intFromFloat(logical_width * scale), @intFromFloat(logical_height * scale), template, git);
}

/// The same at a PHYSICAL size — a 1280 x 720 window at 175 % is a narrow
/// preview, where the bar's secondary chips and Step live in the `⋯` menu.
fn openSized(scale: f32, width: u32, height: u32, template: []const u8, git: bool) !Opened {
    const harness = try allocator.create(Harness);
    errdefer allocator.destroy(harness);
    harness.* = try harness_mod.openShared(allocator, width, height);
    errdefer harness.deinit();
    harness.scale = scale;
    // Its picture's fades land at the same frame on any machine.
    harness.fixed_clock = true;
    const shell = try Shell.init(harness, template, git);
    errdefer shell.deinit();
    try shell.settle(10);
    return .{ .harness = harness, .shell = shell };
}

fn close(opened: Opened) void {
    opened.shell.deinit();
    opened.harness.deinit();
    allocator.destroy(opened.harness);
}

/// True when this machine has a usable `git`.
fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

// ─── Speed ───────────────────────────────────────────────────────────────────

test "the Speed menu's 0.25x runs a quarter of the frames, the chords walk the speeds, and the menu lints clean" {
    for (scales) |scale| {
        const opened = try open(scale, "sandbox3d", false);
        defer close(opened);
        const shell = opened.shell;
        try shell.session.ops().setPlayState(.playing);
        try shell.settle(2);

        // Real time first: one frame of wall time is one frame of game.
        var before = shell.session.frame;
        try shell.settle(60);
        try expectEqual(@as(u64, 60), shell.session.frame - before);

        // The chip opens the menu; the menu lays out clean at this scale.
        try shell.openTimeMenu();
        try expectEqual(@as(usize, 0), try shell.lintFindings(scale));
        if (scale == 1.75) {
            // …and looks the way it was reviewed (`tests/ui/time_menu@1.75.png`).
            try shell.settle(24);
            try fixtures.blessPopover(opened.harness, shell, "time_menu@1.75", preview_pane.time_menu_tag, ds.tokens.current.radius_md, &preview_pane.source_files);
        }

        // 0.25x: sixty frames of wall time are fifteen of game.
        try shell.clickTag(preview_pane.speed_tags[0]);
        try expect(!shell.preview().show_time_menu);
        try expectEqual(@as(f32, 0.25), shell.session.time_scale);
        try expect(std.mem.indexOf(u8, shell.notice(), "0.25×") != null);
        before = shell.session.frame;
        try shell.settle(60);
        try expectEqual(@as(u64, 15), shell.session.frame - before);

        // Faster, twice, from anywhere: back to real time.
        try shell.chord(.period, ctrl_shift);
        try expectEqual(@as(f32, 0.5), shell.session.time_scale);
        try shell.chord(.period, ctrl_shift);
        try expectEqual(@as(f32, 1), shell.session.time_scale);
        try shell.chord(.period, ctrl_shift);
        try expectEqual(@as(f32, 2), shell.session.time_scale);
        before = shell.session.frame;
        try shell.settle(30);
        try expectEqual(@as(u64, 60), shell.session.frame - before);
        try shell.chord(.comma, ctrl_shift);
        try expectEqual(@as(f32, 1), shell.session.time_scale);

        // The bar with its two new chips still lints clean.
        try expectEqual(@as(usize, 0), try shell.lintFindings(scale));
    }
}

test "Step pauses a running game and advances exactly one frame, from the chip and from Ctrl+." {
    for (scales) |scale| {
        const opened = try open(scale, "sandbox3d", false);
        defer close(opened);
        const shell = opened.shell;
        try shell.session.ops().setPlayState(.playing);
        try shell.settle(5);

        try shell.clickTag(Tool.step.tagName().?);
        try expectEqual(api.PlayState.paused, shell.session.play_state);
        const stepped = shell.session.frame;
        // Paused: frames of wall time go by and the game does not move.
        try shell.settle(10);
        try expectEqual(stepped, shell.session.frame);
        try shell.clickTag(Tool.step.tagName().?);
        try expectEqual(stepped + 1, shell.session.frame);
        try shell.chord(.period, ctrl);
        try expectEqual(stepped + 2, shell.session.frame);
        try expectEqual(api.PlayState.paused, shell.session.play_state);
    }
}

test "in a narrow preview Step moves into the ⋯ menu, keeps working there, and the bar still fits" {
    // 1280 x 720 at 175 %: the preview is under 520 logical pixels. The bar
    // keeps the scene's whole name and folds its chips first: Step is a row
    // of `⋯`.
    const opened = try openSized(1.75, 1280, 720, "sandbox3d", false);
    defer close(opened);
    const shell = opened.shell;
    try expect(shell.harness.window().tags.get(Tool.overflow.tagName().?) != null);
    try expect(shell.harness.window().tags.get(Tool.step.tagName().?) == null);
    try expect(shell.harness.window().tags.get(preview_pane.scene_title_tag) != null);
    try shell.session.ops().setPlayState(.playing);
    try shell.settle(5);

    try shell.clickTag(Tool.overflow.tagName().?);
    try expect(shell.preview().show_overflow);
    try shell.settle(2);
    try shell.clickTag(preview_pane.overflow_step_tag);
    try expectEqual(api.PlayState.paused, shell.session.play_state);
    try expect(!shell.preview().show_overflow);
    const stepped = shell.session.frame;
    try shell.chord(.period, ctrl);
    try expectEqual(stepped + 1, shell.session.frame);
    // Every chip whole, Inspect included, and the bar lints clean.
    try expectEqual(@as(usize, 0), try shell.lintFindings(1.75));
}

// ─── Play from here ──────────────────────────────────────────────────────────

test "Play from here draws its first frame from the editor camera's view, and Stop restores the scene camera" {
    for (scales) |scale| {
        const opened = try open(scale, "sandbox3d", false);
        defer close(opened);
        const shell = opened.shell;
        const camera = try shell.entity("Camera");
        const scene_camera = shell.session.world.getComponent(camera, components.Transform).?.*;
        // The person has flown somewhere the scene's camera is not.
        shell.preview().scene.editor_camera = FlyCamera.lookingAt(math.vec3(6, 7, -8), math.vec3(0, 0.5, 0));
        try shell.settle(2);
        const editor_view = shell.preview().scene.editor_camera.viewMatrix();

        try shell.openTimeMenu();
        try shell.clickTag(preview_pane.play_here_tag);
        try expectEqual(api.PlayState.playing, shell.session.play_state);
        // The picture is the GAME's camera now, and that camera looks exactly
        // the way the editor's did: same place, same aim.
        try expectEqual(preview_scene.CameraKind.game, shell.preview().scene.active_camera);
        const drawn = shell.preview().scene.cameraMatrices(16.0 / 9.0).view;
        inline for (0..4) |row| {
            inline for (0..4) |column| try expectApproxEqAbs(editor_view[row][column], drawn[row][column], 1e-4);
        }

        // Stop — the chord, from anywhere — puts both back.
        try shell.chord(.p, ctrl_shift);
        try shell.settle(2);
        try expectEqual(api.PlayState.stopped, shell.session.play_state);
        try expectEqual(preview_scene.CameraKind.editor, shell.preview().scene.active_camera);
        const restored = shell.session.world.getComponent(camera, components.Transform).?.*;
        inline for (0..3) |lane| try expectEqual(scene_camera.position[lane], restored.position[lane]);
        inline for (0..4) |lane| try expectEqual(scene_camera.rotation[lane], restored.rotation[lane]);

        // Ctrl+F5 is the same door, and the session knew the view all along
        // (what the agent's `play_from_here` with no arguments starts from).
        const reported = shell.session.host_view orelse return error.NoHostView;
        try expectApproxEqAbs(@as(f32, 6), reported.position[0], 1e-4);
        try shell.chord(.f5, control);
        try expectEqual(api.PlayState.playing, shell.session.play_state);
        try expectEqual(preview_scene.CameraKind.game, shell.preview().scene.active_camera);
    }
}

test "the agent's play_from_here shows the game camera too, and Stop puts the preview's choice back" {
    const opened = try open(1.0, "sandbox3d", false);
    defer close(opened);
    const shell = opened.shell;
    try shell.settle(2);
    try expectEqual(preview_scene.CameraKind.editor, shell.preview().scene.active_camera);
    // The agent's door (MCP play_from_here), not the person's: the session
    // plays from a view, and the next frame's preview must show the game's
    // camera, exactly as Ctrl+F5 does (the swarmling live drive, 2026-10-03:
    // the preview stayed on the editor camera, so the game looked unchanged).
    try shell.session.ops().playFromHere(.{ .pose = .{ .position = .{ 4, 5, -6 }, .forward = .{ -0.48, -0.53, 0.70 }, .up = .{ 0, 1, 0 } } });
    try shell.settle(2);
    try expectEqual(api.PlayState.playing, shell.session.play_state);
    try expectEqual(preview_scene.CameraKind.game, shell.preview().scene.active_camera);
    try shell.chord(.p, ctrl_shift);
    try shell.settle(2);
    try expectEqual(api.PlayState.stopped, shell.session.play_state);
    try expectEqual(preview_scene.CameraKind.editor, shell.preview().scene.active_camera);
}

// ─── Restart from the last checkpoint ────────────────────────────────────────

test "Restart from the last checkpoint drops the unsaved edit and plays the committed scene" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales, 0..) |scale, round| {
        const opened = try open(scale, "sandbox3d", true);
        defer close(opened);
        const shell = opened.shell;
        const committed = shell.session.stateDigest();
        // An edit no checkpoint saw (the agent's `spawn`, say).
        _ = try shell.session.ops().spawn(.{ .name = "Keg", .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });
        try shell.session.ops().setPlayState(.playing);
        try shell.settle(20);

        // The menu at one scale, the chord at the other: the same door.
        if (round == 0) {
            try shell.openTimeMenu();
            try shell.clickTag(preview_pane.restart_tag);
        } else {
            try shell.chord(.f5, control_shift);
        }
        try expect(std.mem.indexOf(u8, shell.notice(), "Restarted") != null);
        try expectEqual(api.PlayState.playing, shell.session.play_state);
        try expect(shell.session.findEntityByName("Keg") == null);
        try shell.chord(.p, ctrl_shift);
        try expectEqual(committed, shell.session.stateDigest());
    }
}

// ─── Pause on error ──────────────────────────────────────────────────────────

test "a script error pauses on its frame, selects the entity, opens the drawer and scrolls the tree to it" {
    for (scales) |scale| {
        const opened = try open(scale, "sandbox3d", false);
        defer close(opened);
        const shell = opened.shell;
        const session_ops = shell.session.ops();
        try shell.write("scripts/fails.lua",
            \\function on_update(self, dt)
            \\  self.state.frames = (self.state.frames or 0) + 1
            \\  if self.state.frames == 10 then
            \\    error("the tenth frame")
            \\  end
            \\end
        );
        // The Cube goes where no one is looking: below thirty other rows,
        // inside a collapsed parent.
        for (0..30) |index| {
            var name_buffer: [16]u8 = undefined;
            _ = try session_ops.spawn(.{ .name = try std.fmt.bufPrint(&name_buffer, "Filler {d}", .{index}) });
        }
        const rig = try session_ops.spawn(.{ .name = "Rig" });
        const cube = try shell.entity("Cube");
        try session_ops.reparent(.{ .entity = cube, .parent = rig, .keep_world = true });
        var script = components.ScriptComponent{};
        script.setPath("scripts/fails.lua");
        try shell.session.world.setComponent(cube, components.ScriptComponent, script);
        try shell.preview().drawer.tree.setExpanded(shell.session.allocator, rig, false);
        try session_ops.setTimeControls(.{ .pause_on_error = true });
        try expect(!shell.preview().drawer.state.open);

        try session_ops.setPlayState(.playing);
        try shell.settle(40);
        try expectEqual(api.PlayState.paused, shell.session.play_state);
        try expectEqual(@as(u64, 10), shell.session.frame);
        // In front of the person: the drawer is open on the entity, its
        // parent has opened, and the note names the frame and the entity.
        try expect(shell.preview().drawer.state.open);
        try expectEqual(@as(?api.Entity, cube), shell.preview().drawer.state.selected());
        try expect(shell.preview().drawer.tree.isExpanded(rig));
        try expect(shell.preview().drawer.tree.rowIndexOf(cube) != null);
        try expect(std.mem.indexOf(u8, shell.notice(), "Cube") != null);
        try expect(std.mem.indexOf(u8, shell.notice(), "frame 9") != null);

        // …and its row is on screen in the tree, not below the fold.
        try shell.settle(24);
        const list = shell.preview().drawer.chrome.tree_list;
        var dump = try ui_dump.captureUi(allocator, shell.harness, shell, .{ .scale = scale });
        defer dump.deinit();
        var visible = false;
        for (dump.frame.widgets) |widget| {
            if (!std.mem.eql(u8, widget.text, "Cube")) continue;
            const middle = widget.physical.y + widget.physical.h / 2;
            if (middle >= list.y and middle <= list.y + list.h) visible = true;
        }
        if (!visible) {
            std.debug.print("@{d}: the Cube row is not inside the tree list {d},{d} {d}x{d}\n", .{ scale, list.x, list.y, list.w, list.h });
            return error.RowNotShown;
        }
    }
}

// ─── Replay, from the recording card ─────────────────────────────────────────

test "the recording card's Replay runs the replay op, leaves the live world alone, and works twice" {
    for (scales) |scale| {
        const opened = try open(scale, "sandbox3d", false);
        defer close(opened);
        const shell = opened.shell;
        try shell.write("replays/bug.replay",
            \\{"zigame_replay":1,"scene":"scenes/main.json","seed":1}
            \\{"frame":30}
        );
        // The live world somewhere no scene file describes, paused (a step
        // from stopped leaves it paused), so a frame of wall time does not
        // move it either.
        try shell.session.ops().step(7);
        try shell.settle(2);
        const digest = shell.session.stateDigest();
        const frame = shell.session.frame;
        try expectEqual(api.PlayState.paused, shell.session.play_state);

        shell.scene.chat.offerRecording(31, 1, "replays/bug.replay");
        try shell.settle(4);
        const entries_before = shell.scene.chat.convo.entries.items.len;
        try shell.clickTag(chat_pane.recording_replay_tag);
        try shell.settle(2);
        // A verdict line arrived; the world did not move a bit.
        try expectEqual(entries_before + 1, shell.scene.chat.convo.entries.items.len);
        try expectEqual(digest, shell.session.stateDigest());
        try expectEqual(frame, shell.session.frame);
        try expectEqual(api.PlayState.paused, shell.session.play_state);
        // The button comes back: a second press runs it again.
        try shell.clickTag(chat_pane.recording_replay_tag);
        try shell.settle(2);
        try expectEqual(entries_before + 2, shell.scene.chat.convo.entries.items.len);
        try expectEqual(digest, shell.session.stateDigest());
    }
}

/// A shell whose zigame is the released 1.1.0, with 1.0.0 beside it and a
/// recording that one made.
const WithOlder = struct {
    opened: Opened,
    older: engine_tests.Older,
    go_on: std.atomic.Value(bool) = .init(false),

    const path = "replays/old.replay";

    fn init(self: *WithOlder, scale: f32) !void {
        const opened = try open(scale, "sandbox3d", false);
        errdefer close(opened);
        self.* = .{ .opened = opened, .older = try .init(opened.shell.session, true) };
        self.older.old.hold = &self.go_on;
        self.older.old.says = engine_tests.old_answer;
        try opened.shell.write(path, "{\"zigame_replay\":1,\"scene\":\"scenes/main.json\",\"seed\":1,\"engine\":\"1.0.0\"}\n{\"frame\":30}\n");
        try self.frame();
    }

    fn deinit(self: *WithOlder) void {
        close(self.opened);
        self.older.deinit();
    }

    /// One frame of the editor, its session's calls and its chat included.
    fn frame(self: *WithOlder) !void {
        const shell = self.opened.shell;
        _ = shell.session.pump();
        shell.scene.chat.pumpAgent();
        try shell.frame();
    }

    /// Frames until 1.0.0 plays (true) or plays no more.
    fn until(self: *WithOlder, playing: bool) !void {
        var patience: Patience = .start(std.testing.io, "1.0.0 to play, or to be done");
        const replays = &self.opened.shell.session.replays;
        while ((if (playing) self.older.old.playing.load(.acquire) else !replays.playsForPerson(path)) == false) {
            _ = patience.due();
            try self.frame();
        }
        for (0..3) |_| try self.frame();
    }

    fn entries(self: *WithOlder) []@import("conversation.zig").Entry {
        return self.opened.shell.scene.chat.convo.entries.items;
    }
};

test "a recording another zigame made plays while the window goes on: its button is Stop, and its verdict says who played it" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    for (scales) |scale| {
        var with: WithOlder = undefined;
        try with.init(scale);
        defer with.deinit();
        const shell = with.opened.shell;
        const digest = shell.session.stateDigest();
        shell.scene.chat.offerRecording(31, 1, WithOlder.path);
        for (0..4) |_| try with.frame();
        const before = with.entries().len;

        // It plays, the frames go on, and the button ends it.
        try shell.clickTag(chat_pane.recording_replay_tag);
        try with.until(true);
        try expectEqual(before + 1, with.entries().len);
        try std.testing.expectEqualStrings("Playing replays/old.replay on the zigame that recorded it…", with.entries()[before].system.text);
        try expect(shell.session.replays.playsForPerson(WithOlder.path));
        try shell.shot("recording-played-elsewhere");
        try shell.clickTag(chat_pane.recording_replay_tag);
        try with.until(false);
        try expect(with.older.old.stopped.load(.acquire));
        try expectEqual(before + 2, with.entries().len);
        try std.testing.expectEqualStrings("Stopped playing replays/old.replay.", with.entries()[before + 1].system.text);

        // Again, to its end: what 1.0.0 said, by its name.
        with.go_on.store(true, .release);
        try shell.clickTag(chat_pane.recording_replay_tag);
        try with.until(false);
        try expectEqual(before + 4, with.entries().len);
        const verdict = with.entries()[before + 3].err;
        try expect(std.mem.indexOf(u8, verdict.details, "note: recorded on zigame 1.0.0, which played it, in a copy of the project\n") != null);
        try expectEqual(digest, shell.session.stateDigest());
        try expect(try with.older.copiesGone());
    }
}

test "a typed /replay of one goes the same way, with a card to stop it by" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var with: WithOlder = undefined;
    try with.init(1.0);
    defer with.deinit();
    const shell = with.opened.shell;
    const before = with.entries().len;
    try expect(shell.scene.chat.runSlash("/replay replays/old.replay --until 9", false));
    try with.until(true);
    try expectEqual(before + 2, with.entries().len);
    try expectEqual(@as(u64, 31), with.entries()[before].recording.frames);
    try std.testing.expectEqualStrings(WithOlder.path, with.entries()[before].recording.path);
    try shell.clickTag(chat_pane.recording_replay_tag);
    try with.until(false);
    try expect(with.older.old.stopped.load(.acquire));
    // This version's own are answered on the spot, as ever.
    try shell.write("replays/mine.replay", "{\"zigame_replay\":1,\"scene\":\"scenes/main.json\",\"seed\":1}\n{\"frame\":5}\n");
    const now = with.entries().len;
    try expect(shell.scene.chat.runSlash("/replay replays/mine.replay", false));
    try expectEqual(now + 1, with.entries().len);
    try expect(std.mem.indexOf(u8, with.entries()[now].system.text, "reproduced") != null);
}

test "/replays lists the recordings on disk as cards, and the newest card's Replay runs it" {
    for (scales) |scale| {
        const opened = try open(scale, "sandbox3d", false);
        defer close(opened);
        const shell = opened.shell;
        // Two recordings from earlier sessions, named the way Record names
        // them, and one file that is not a recording at all.
        try shell.write("replays/20260101-090000.replay",
            \\{"zigame_replay":1,"scene":"scenes/main.json","seed":1}
            \\{"frame":20}
        );
        try shell.write("replays/20260102-090000.replay",
            \\{"zigame_replay":1,"scene":"scenes/main.json","seed":1}
            \\{"frame":30}
        );
        try shell.write("replays/junk.replay", "not a replay\n");
        const digest = shell.session.stateDigest();

        // Typed in full, one Enter: `/replays` runs `list_replays`.
        try shell.clickTag(chat_pane.composer_tag);
        for ("/replays") |letter| {
            try shell.harness.open();
            try shell.harness.typeText(&.{letter});
            shell.draw();
            try shell.harness.close();
        }
        try shell.settle(1);
        try shell.chord(.enter, .none);
        try shell.settle(4);

        var cards: usize = 0;
        var newest: []const u8 = "";
        var unreadable = false;
        for (shell.scene.chat.convo.entries.items) |entry| switch (entry) {
            .recording => |card| {
                cards += 1;
                newest = card.path;
            },
            .system => |note| {
                if (std.mem.indexOf(u8, note.text, "junk.replay") != null) unreadable = true;
            },
            else => {},
        };
        try expectEqual(@as(usize, 2), cards);
        try std.testing.expectEqualStrings("replays/20260102-090000.replay", newest);
        try expect(unreadable);

        // The newest card's Replay: the `replay` op, and a verdict line naming
        // that file; the live world never moved.
        const before = shell.scene.chat.convo.entries.items.len;
        try shell.clickTag(chat_pane.recording_replay_tag);
        try shell.settle(2);
        try expectEqual(before + 1, shell.scene.chat.convo.entries.items.len);
        const verdict = shell.scene.chat.convo.entries.items[before];
        try expect(verdict == .system);
        try expect(std.mem.indexOf(u8, verdict.system.text, "20260102-090000") != null);
        try expectEqual(digest, shell.session.stateDigest());
        try expectEqual(api.PlayState.stopped, shell.session.play_state);
    }
}
