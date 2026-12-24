//! **Play and time controls** (docs/TESTING.md -> "Time controls"): Play, Pause, Stop,
//! Step, the speeds, play from here, restart from the checkpoint, and the time menu; the
//! overlay bar's recording and the snapshots sheet.
//!
//! Methods of `PreviewPane`, re-declared on it (`preview_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const world_renderer = @import("../gpu/world_renderer.zig");
const time_controls = @import("../ops/time_controls.zig");
const harness_cards = @import("harness_cards.zig");
const context_mod = @import("context.zig");
const log = @import("../util/log.zig").scoped(.preview);
const notice_bytes: usize = context_mod.DirectEdits.caption_bytes;
const preview_pane = @import("preview_pane.zig");
const PreviewPane = preview_pane.PreviewPane;
const snapshot_name_bytes = preview_pane.snapshot_name_bytes;
const max_snapshot_rows = preview_pane.max_snapshot_rows;
const Tool = preview_pane.Tool;
const glassEdges = preview_pane.glassEdges;
const snapshot_sheet_tag = preview_pane.snapshot_sheet_tag;
const snapshot_row_tag = preview_pane.snapshot_row_tag;
const time_menu_tag = preview_pane.time_menu_tag;
const speed_tags = preview_pane.speed_tags;
const pause_on_error_tag = preview_pane.pause_on_error_tag;
const play_here_tag = preview_pane.play_here_tag;
const restart_tag = preview_pane.restart_tag;
const time_menu_width = preview_pane.time_menu_width;
const fittedSheetRect = preview_pane.fittedSheetRect;
const RecordingOffer = preview_pane.RecordingOffer;
const checkpoint_ops = @import("../ops/checkpoint_ops.zig");
const recordings = @import("recordings.zig");

/// **`Ctrl+P`**: the tool bar's Play and Pause on one key. Play from
/// stopped flushes the checkpoint an edit owes first, exactly as the chip
/// does — the snapshot Play takes is of the edit-mode scene.
pub fn togglePlay(self: *PreviewPane) void {
    switch (self.scene.playState()) {
        .playing => {
            self.scene.pause();
            self.setNotice("Paused");
        },
        .paused => {
            self.scene.play();
            self.setNotice("Playing");
        },
        .stopped => {
            // While lanes exist, the picked copy plays in its own window.
            if (self.playCopyInWindow()) return;
            self.flushCheckpoint();
            self.scene.play();
            self.setNotice("Playing");
        },
    }
}

/// **A game's Quit, in the editor** (a `quit_game` row: the title's or the
/// win screen's Quit button): `zigame run` closes its window; here the game
/// is the preview, so Quit is Stop — the Stop chip's, recording and all —
/// and the request is spent so the next Play plays. The editor read it
/// nowhere until 2026-10-14 (`play_quit_tests.zig`).
pub fn answerQuit(self: *PreviewPane) void {
    const session = self.scene.session;
    if (!session.quit_requested) return;
    session.quit_requested = false;
    if (self.scene.playState() == .stopped) return;
    self.stopPlay();
    self.setNotice("The game quit — Play stopped");
}

/// **`Ctrl+Shift+P`**: the Stop chip. A recording is finished BEFORE the
/// world is restored, so its closing digest is the state the run ended in.
pub fn stopPlay(self: *PreviewPane) void {
    if (self.scene.playState() == .stopped) return;
    if (self.recorder.isRecording()) self.stopRecording();
    self.scene.stop();
    self.setNotice("Stopped");
}

/// **Step** (the chip, `Ctrl+.`): one fixed frame. A running game pauses
/// first, so the step is the frame after the one on screen.
pub fn stepFrame(self: *PreviewPane) void {
    const session = self.scene.session;
    if (session.play_state == .stopped) self.flushCheckpoint();
    if (session.play_state == .playing) self.scene.pause();
    session.ops().step(1) catch |err| {
        log.err("step: {s}", .{@errorName(err)});
        return self.setNotice("Step failed (see the log drawer)");
    };
    var buffer: [notice_bytes]u8 = undefined;
    self.setNotice(std.fmt.bufPrint(&buffer, "Frame {d}", .{session.frame}) catch "Stepped");
}

/// A speed from the time menu (or `Ctrl+Shift+,` / `Ctrl+Shift+.`), through
/// `set_time_controls`: how many fixed steps a real second holds, never
/// how long one is.
pub fn setSpeed(self: *PreviewPane, scale: f32) void {
    self.scene.session.ops().setTimeControls(.{ .scale = scale }) catch |err| {
        log.err("speed {d}: {s}", .{ scale, @errorName(err) });
        return self.setNotice("That speed is not one the game can run at");
    };
    var label_buffer: [16]u8 = undefined;
    var buffer: [notice_bytes]u8 = undefined;
    const label = time_controls.label(&label_buffer, scale);
    const what = if (scale < 1) " — slow motion" else if (scale > 1) " — fast-forward" else " — real time";
    self.setNotice(std.fmt.bufPrint(&buffer, "Speed {s}{s}", .{ label, what }) catch "Speed changed");
}

/// The time menu's "Pause on error" row.
pub fn togglePauseOnError(self: *PreviewPane) void {
    const on = !self.scene.session.pause_on_error;
    self.scene.session.ops().setTimeControls(.{ .pause_on_error = on }) catch return;
    self.setNotice(if (on) "A script error will pause the game on its frame" else "Script errors no longer pause the game");
}

/// **The editor's camera as a view** — what Play from here starts from, and
/// what the session is told every frame (`Session.host_view`) so the
/// agent's `play_from_here` with no view means the same thing.
pub fn editorPose(self: *const PreviewPane) api.CameraPose {
    const camera = &self.scene.editor_camera;
    const position = camera.position();
    const forward = camera.forward();
    const up = camera.up();
    return .{
        .position = .{ position[0], position[1], position[2] },
        .forward = .{ forward[0], forward[1], forward[2] },
        .up = .{ up[0], up[1], up[2] },
        .orthographic = camera.mode == .orthographic,
        .ortho_size = camera.ortho_size,
    };
}

/// **Play from here** (`Ctrl+F5`, the time menu): the game starts with its
/// camera where the editor's is. A recording is finished and an owed edit
/// checkpointed first, exactly as Stop and Play do; the preview then shows
/// the GAME's camera — the editor's own view of a game that started from
/// it would look like nothing happened — and the next Stop puts the
/// preview's choice back along with the scene's camera.
pub fn playFromHere(self: *PreviewPane) void {
    const session = self.scene.session;
    if (self.recorder.isRecording()) self.stopRecording();
    if (session.play_state == .stopped) self.flushCheckpoint();
    session.ops().playFromHere(.{ .pose = self.editorPose() }) catch |err| {
        log.err("play from here: {s}", .{@errorName(err)});
        return self.setNotice("Play from here failed (see the log drawer)");
    };
    self.followPlayFromHere();
    self.setNotice("Playing from here — Stop puts the scene's camera back");
}

/// Show the game's camera once a `play_from_here` has played, whichever
/// door called it — the time menu, Ctrl+F5, or the agent's tool (which
/// until 2026-10-03 left the preview on the editor's view, so the game
/// seemed not to start from anywhere). Stop puts the choice back.
pub fn followPlayFromHere(self: *PreviewPane) void {
    const count = self.scene.session.play_from_here_count;
    if (count == self.seen_play_from_here) return;
    self.seen_play_from_here = count;
    if (self.scene.session.play_state == .stopped) return;
    if (self.camera_before_play == null) self.camera_before_play = self.scene.active_camera;
    self.scene.active_camera = .game;
}

/// **Restart from the last checkpoint** (`Ctrl+Shift+F5`, the time menu):
/// the open scene as the last commit has it, played; nothing is written.
pub fn restartFromCheckpoint(self: *PreviewPane) void {
    const session = self.scene.session;
    if (self.recorder.isRecording()) self.stopRecording();
    // A stopped editor owes its last direct edits a checkpoint first: they
    // are the person's, and "the last checkpoint" should include them.
    if (session.play_state == .stopped) self.flushCheckpoint();
    session.ops().restartFromCheckpoint() catch |err| {
        log.err("restart from checkpoint: {s}", .{@errorName(err)});
        return self.setNotice(switch (err) {
            error.NotSupported => "Nothing to restart from: this project has no checkpoints",
            error.NotFound => "The last checkpoint does not have this scene",
            else => "Restart failed (see the log drawer)",
        });
    };
    self.setNotice("Restarted from the last checkpoint");
}

/// **Pause on error, in the editor.** The session paused itself and
/// selected the entity (`Session.pauseOnError`), and `syncSelection` has
/// already mirrored that. What the preview adds is where a person looks:
/// the drawer opens, the tree reveals the row — its collapsed parents
/// open, and the tree scrolls to it because the primary changed — and the
/// status strip names the frame and the entity. Once per pause.
pub fn trackErrorPause(self: *PreviewPane) void {
    const session = self.scene.session;
    if (session.error_trips == self.seen_error_trips) return;
    self.seen_error_trips = session.error_trips;
    const pause = session.error_pause orelse return;
    const what = switch (pause.kind) {
        .script_error => "a script error",
        .nan_guard => "a value that is not a number",
    };
    var buffer: [notice_bytes]u8 = undefined;
    const entity = pause.entity orelse {
        self.setNotice(std.fmt.bufPrint(&buffer, "Paused on frame {d}: {s}", .{ pause.frame, what }) catch "Paused on an error");
        return;
    };
    if (!session.world.isAlive(entity)) return;
    self.drawer.state.open = true;
    self.drawer.tree.reveal(session.allocator, &session.world, entity) catch {};
    const name = session.world.getName(entity) orelse "an entity";
    self.setNotice(std.fmt.bufPrint(&buffer, "Paused on frame {d}: {s} in {s}", .{ pause.frame, what, name }) catch "Paused on an error");
}

/// The Record toggle (and `Ctrl+Shift+R`). Starting always begins a **fresh
/// Play**: a replay run loads the scene and steps from frame 0, so a
/// recording that started in the middle of a session would replay against a
/// world that never existed. Stop-then-Play is a real Stop, so anything
/// tuned while playing is still offered back by the Keep card.
pub fn toggleRecord(self: *PreviewPane) void {
    if (self.recorder.isRecording()) return self.stopRecording();
    const session = self.scene.session;
    self.recording_notice.open = false;
    // Pressed while another is watched: that one is done with.
    self.watched = null;
    if (session.play_state != .stopped) {
        session.ops().setPlayState(.stopped) catch |err| {
            log.err("record: stop failed: {s}", .{@errorName(err)});
            self.setNotice("Could not restart play to record");
            return;
        };
    }
    // The video and any replay start from the scene on disk, so what is about
    // to be played goes there first, as a checkpoint would write it.
    self.flushCheckpoint();
    _ = checkpoint_ops.saveOpenScene(session) catch |err| {
        log.err("record: the scene was not saved: {s}", .{@errorName(err)});
        self.setNotice("Recording could not start: the scene could not be saved (see the log drawer)");
        return;
    };
    self.recordings.begin();
    self.recorder.start(self.allocator, session) catch |err| {
        log.err("record: {s}", .{@errorName(err)});
        self.setNotice("Recording could not start (see the log drawer)");
        return;
    };
    session.ops().setPlayState(.playing) catch |err| {
        log.err("record: play failed: {s}", .{@errorName(err)});
        self.recorder.cancel();
        self.setNotice("Recording could not start (see the log drawer)");
        return;
    };
    self.setNotice("Recording a video. The red button or Stop ends it");
}

/// Finish the recording and write `replays/<timestamp>.replay`. Its video is
/// made from that (`recordings.zig`), and two cards say so: the notice over the
/// picture, and the chat's (`Shell.update` hands the result over).
pub fn stopRecording(self: *PreviewPane) void {
    if (!self.recorder.isRecording()) return;
    const session = self.scene.session;
    // The strip's "Recording a video" ends with it: Stop puts the clock back
    // to 0, where that note was made, and it would stay up.
    self.notice_len = 0;
    // A slip of the finger, or Record pressed again where Stop was meant: say
    // so, and leave no file behind.
    const frames = self.recorder.length(session) + 1;
    if (frames < recordings.min_frames) {
        self.recorder.cancel();
        const seconds = @as(f64, @floatFromInt(frames)) / @as(f64, @floatFromInt(recordings.frames_per_second));
        var words: [120]u8 = undefined;
        self.recording_notice.say(std.fmt.bufPrint(&words, "Too short to keep: it ran for {d:.1} seconds. Record plays the game and records until you stop it.", .{seconds}) catch "Too short to keep");
        return;
    }
    const millis = std.Io.Timestamp.now(session.io, .real).toMilliseconds();
    const finished = self.recorder.finish(self.allocator, session, millis) catch |err| {
        log.err("recording not written: {s}", .{@errorName(err)});
        self.recorder.cancel();
        self.recording_notice.say("The recording could not be written (see the log drawer)");
        return;
    };
    if (self.recordings.add(session, finished.path, finished.frames)) |item| {
        self.recording_notice.show(item);
    } else |err| {
        log.err("recording: {s}", .{@errorName(err)});
    }
    if (self.recording_offer) |old| self.allocator.free(old.path);
    self.recording_offer = .{ .path = finished.path, .frames = finished.frames, .rows = finished.rows };
}

/// The finished recording, taken once (`Shell.update` → the chat card).
/// The caller owns `path` and frees it.
pub fn takeRecordingOffer(self: *PreviewPane) ?RecordingOffer {
    const offer = self.recording_offer orelse return null;
    self.recording_offer = null;
    return offer;
}

/// True while a `.replay` is being recorded (the bar's Record button is lit
/// and the status strip says so).
pub fn isRecording(self: *const PreviewPane) bool {
    return self.recorder.isRecording();
}

/// The overlay bar's **Snapshot**: write the live world to
/// `snapshots/<name>.json` through the same `ops.snapshot` the agent's tool
/// and `zigame snapshot` call.
pub fn takeSnapshot(self: *PreviewPane, name: []const u8) void {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (trimmed.len == 0) return self.setNotice("A snapshot needs a name");
    self.scene.session.ops().snapshot(.{ .name = trimmed }) catch |err| {
        log.err("snapshot: {s}", .{@errorName(err)});
        var failed_buffer: [notice_bytes]u8 = undefined;
        self.setNotice(std.fmt.bufPrint(&failed_buffer, "Snapshot failed: {s}", .{@errorName(err)}) catch "Snapshot failed");
        return;
    };
    self.snapshot_index += 1;
    var buffer: [notice_bytes]u8 = undefined;
    self.setNotice(std.fmt.bufPrint(&buffer, "Snapshot saved: snapshots/{s}.json", .{trimmed}) catch "Snapshot saved");
}

/// Open the inline name field with the next default name in it, so Enter is
/// always a complete action.
pub fn openSnapshotField(self: *PreviewPane) void {
    self.snapshot_naming = true;
    self.snapshot_name_focused = false;
    @memset(&self.snapshot_name, 0);
    var buffer: [snapshot_name_bytes]u8 = undefined;
    const suggestion = harness_cards.defaultSnapshotName(&buffer, self.snapshot_index + 1);
    const length = @min(suggestion.len, self.snapshot_name.len - 1);
    @memcpy(self.snapshot_name[0..length], suggestion[0..length]);
}

/// Commit whatever the inline field holds and close it.
pub fn commitSnapshotField(self: *PreviewPane) void {
    self.snapshot_naming = false;
    self.snapshot_name_focused = false;
    self.takeSnapshot(std.mem.sliceTo(&self.snapshot_name, 0));
}

/// `snapshots/*.json`, for the Load sheet. Read when the sheet OPENS, not
/// per frame: the sheet is transient, and this is one op call.
///
/// `ops.listSnapshots` reads each file's HEADER — the scene, the frame and
/// the digest — which is the same answer the agent's tool and the CLI get,
/// and more than the directory walk this used to do could ever say.
pub fn refreshSnapshotList(self: *PreviewPane) void {
    self.snapshot_row_count = 0;
    self.snapshots_left_out = 0;
    const summaries = self.scene.session.ops().listSnapshots(self.allocator) catch |err| {
        log.warn("snapshots not listed: {s}", .{@errorName(err)});
        return;
    };
    defer Session.freeSnapshotSummaries(self.allocator, summaries);
    for (summaries) |summary| {
        if (self.snapshot_row_count == max_snapshot_rows or summary.name.len == 0 or summary.name.len >= snapshot_name_bytes) {
            self.snapshots_left_out += 1;
            continue;
        }
        const row = &self.snapshot_rows[self.snapshot_row_count];
        row.* = .{};
        @memcpy(row.name[0..summary.name.len], summary.name);
        row.name_len = summary.name.len;
        row.broken = summary.reason.len > 0;
        const detail = if (row.broken)
            std.fmt.bufPrint(&row.detail, "unreadable: {s}", .{summary.reason}) catch summary.reason
        else if (summary.scene.len > 0)
            std.fmt.bufPrint(&row.detail, "{s} · frame {d}", .{ summary.scene, summary.frame }) catch ""
        else
            std.fmt.bufPrint(&row.detail, "frame {d}", .{summary.frame}) catch "";
        row.detail_len = @min(detail.len, row.detail.len);
        self.snapshot_row_count += 1;
    }
}

/// The overlay bar's **Load snapshot**: `ops.loadSnapshot`, which swaps the
/// PLAYED world for the snapshot's; Stop still restores the edit-mode scene
/// (docs/TESTING.md "Snapshots").
///
/// **From a stopped editor it plays FROM the snapshot**: Play first —
/// finishing a recording and committing an owed edit exactly as Play from
/// here does, so Play's own snapshot is the scene being edited — then the
/// load. That is "test the boss fight without playing to it", and Stop
/// comes back to the scene. Loading while stopped would instead make the
/// snapshot the world being EDITED (the op's stopped arm), where the next
/// direct edit's checkpoint would write a mid-game world into the scene
/// file — so the editor never asks for that.
pub fn loadSnapshotNamed(self: *PreviewPane, name: []const u8) void {
    const session = self.scene.session;
    const from_stopped = session.play_state == .stopped;
    if (from_stopped) {
        if (self.recorder.isRecording()) self.stopRecording();
        self.flushCheckpoint();
        self.scene.play();
    }
    session.ops().loadSnapshot(name) catch |err| {
        log.err("load_snapshot {s}: {s}", .{ name, @errorName(err) });
        // Nothing was loaded: back to editing, as the person left it.
        if (from_stopped) self.scene.stop();
        var failed_buffer: [notice_bytes]u8 = undefined;
        self.setNotice(std.fmt.bufPrint(&failed_buffer, "Load failed: {s}", .{@errorName(err)}) catch "Load failed");
        return;
    };
    var buffer: [notice_bytes]u8 = undefined;
    if (from_stopped) {
        // A long name drops the reminder rather than the name.
        self.setNotice(std.fmt.bufPrint(&buffer, "Playing from snapshots/{s}.json — Stop returns to the scene", .{name}) catch
            std.fmt.bufPrint(&buffer, "Playing from snapshots/{s}.json", .{name}) catch "Playing from a snapshot");
    } else {
        self.setNotice(std.fmt.bufPrint(&buffer, "Loaded snapshots/{s}.json", .{name}) catch "Snapshot loaded");
    }
}

/// Catch the Stop transition: the engine restores the world from its
/// snapshot as it always has, and this decides whether there is anything to
/// offer putting back (`Shell.update` hands the count to the chat pane).
pub fn trackPlayState(self: *PreviewPane) void {
    const state = self.scene.session.play_state;
    defer self.last_play_state = state;
    if (state == self.last_play_state) return;
    // **Play shows the game**:
    // from stopped, whoever pressed Play — the bar, F5, the
    // agent's `play` — the picture switches to the game's camera, so a
    // `FollowCamera` is seen following. A Fox Islands game stayed on the
    // editor's still view, and the fox ran out of it. A
    // scene with no camera of its own stays where it is.
    if (self.last_play_state == .stopped and state != .stopped) {
        if (world_renderer.hasActiveCamera(&self.scene.session.world) and self.scene.active_camera != .game) {
            if (self.camera_before_play == null) self.camera_before_play = self.scene.active_camera;
            self.scene.active_camera = .game;
        }
    }
    if (self.last_play_state == .stopped) self.notePlayChange(true);
    // A fresh play session empties the list by itself: the Session does it
    // at Play (`beginPlayChanges`), so an agent's `play` does too.
    if (state != .stopped) return;
    // Stop ends a recording however it was pressed — the bar's button, the
    // `/stop` command, the agent's `stop` tool. The bar's Stop finishes it
    // one step earlier (while the played world is still live, so the file
    // gets a closing digest); this is the net for every other route.
    if (self.recorder.isRecording()) self.stopRecording();
    self.notePlayChange(false);
    // Play (or Play from here) switched the picture to the game's camera;
    // Stop switches it back, whoever pressed Stop.
    if (self.camera_before_play) |kind| {
        self.scene.active_camera = kind;
        self.camera_before_play = null;
    }
    const changes = &self.scene.session.play_changes;
    if (changes.isEmpty()) return;
    self.keep_offer = @intCast(changes.count());
}

/// The inline name field beside the Snapshot button: it opens with
/// `snapshot-<n>` already in it, Enter writes it and Esc closes it, so the
/// fast path is two keys and the slow one is typing a name that means
/// something ("mid-jump").
///
/// ⚠ **A field that opens must TAKE the keyboard, with its text selected**
/// (the rule `/history`'s Save version field and the drawer's `F2` rename
/// paid for). It used to open unfocused: typing a name went to the
/// editor's own keys instead — `Ctrl+A` selected every entity — and only
/// the suggested name could ever be saved. dvui applies focus at the end of
/// a frame, so the field asks every frame until it has it.
pub fn drawSnapshotField(self: *PreviewPane) void {
    const theme = ds.tokens.current;
    var wrap = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_3xs }, .{
        .min_size_content = .{ .w = 150, .h = 0 },
        .gravity_y = 0.5,
    });
    const style = ds.textInput(@src(), &self.snapshot_name).size(.sm).expand(.horizontal);
    const border = if (self.snapshot_name_focused) theme.accent else theme.border_input;
    var options = style.inputOpts(border);
    // No margin: the field is a control-height box in a row of chips, and
    // the input's own 4 px above and below made the row 36 px tall — every
    // chip then sat 4 px off its centre line while the field was open.
    options.margin = dvui.Rect.all(0);
    var entry: dvui.TextEntryWidget = undefined;
    entry.init(@src(), .{
        .text = .{ .buffer = &self.snapshot_name },
        .placeholder = "snapshot name",
        .placeholder_color = theme.text_ghost,
        .focus_border = false,
    }, options);
    if (!self.snapshot_name_focused) {
        dvui.focusWidget(entry.data().id, null, null);
        entry.textLayout.selection.selectAll();
    }
    // Enter commits, Esc closes — taken in the field's own event loop,
    // because a focused text entry is handed the key first and a handler
    // downstream of it would never see one.
    var committed = false;
    var cancelled = false;
    for (dvui.events()) |*event| {
        if (!entry.matchEvent(event)) continue;
        if (event.evt == .key) {
            const key = event.evt.key;
            const is_enter = key.code == .enter or key.code == .kp_enter;
            if (is_enter or key.code == .escape) {
                event.handle(@src(), entry.data());
                if (key.action == .down) {
                    if (is_enter) committed = true else cancelled = true;
                }
                continue;
            }
        }
        entry.processEvent(event);
    }
    entry.draw();
    self.snapshot_name_focused = if (dvui.focusedWidgetId()) |id| id == entry.data().id else false;
    entry.deinit();
    wrap.deinit();
    // The confirm button is drawn whatever the keys did, so it never jumps.
    const confirmed = ds.iconButton(@src(), "snapshot_confirm", ds.icons.check).variant(.accent_ghost).size(.sm).draw();
    if (committed or confirmed) {
        self.commitSnapshotField();
        return;
    }
    if (cancelled) {
        self.snapshot_naming = false;
        self.snapshot_name_focused = false;
    }
}

/// The snapshots' search, and its clear button.
pub const snapshot_search_tag = "preview-snapshot-search";
pub const snapshot_search_clear_tag = "preview-snapshot-search-clear";

/// What the search reads of a snapshot: its name, and its scene.
fn snapshotEntry(row: *const preview_pane.SnapshotRow) list_find.Entry {
    return .{ .name = row.nameText(), .about = row.detailText() };
}

/// The Load-snapshot sheet: a transient list of `snapshots/*.json` over the
/// preview (D10 — never chrome), closed by Esc, its own `×` or the button.
pub fn drawSnapshotSheet(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    const theme = ds.tokens.current;
    var sheet = ds.glass(@src())
        .rect(fittedSheetRect(free, .{ .tag = snapshot_sheet_tag, .width = 420 }))
        .scene(scene)
        .tag(snapshot_sheet_tag)
        .gap(theme.space_2xs)
        .padding(layout.snap(theme.space_lg))
        .radius(theme.radius_lg)
        .draw();
    defer sheet.deinit();
    // A key opened it (F1, a chip pressed with Enter): the keyboard goes
    // with it (`theme_dvui.focusGlassOnPress`).
    theme_dvui.focusGlassOnPress(sheet);
    // The search has the keyboard, and a field's keys never reach the pane's
    // own Esc (`preview_input.escapeStack`).
    if (dvui.focusedSubwindowId() == dvui.subwindowCurrentId() and self.snapshot_search.escaped()) {
        self.show_snapshots = false;
        return;
    }

    {
        // One control height, like every other sheet's header: a taller
        // row put the title half a physical pixel off the close button's
        // centre line at 175 % (`ui_lint` row_centre).
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
        });
        defer header.deinit();
        // Stopped, a row starts Play from it; playing, it swaps the live
        // world (`loadSnapshotNamed`). The title says which.
        const title = if (self.scene.playState() == .stopped) "Play from a snapshot" else "Load a snapshot";
        dvui.labelNoFmt(@src(), title, .{}, .{
            .font = ds.fontMedium(theme.font_size_lg),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
            .gravity_y = 0.5,
        });
        ds.spacer(@src());
        if (ds.iconButton(@src(), "close_snapshots", ds.icons.x).variant(.ghost).size(.sm).draw()) self.show_snapshots = false;
    }

    if (self.snapshot_row_count == 0) {
        dvui.labelNoFmt(@src(), "No snapshots yet — press Snapshot while the game is running.", .{}, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.muted) },
            .expand = .horizontal,
        });
        return;
    }

    self.snapshot_search.draw(@src(), self.snapshot_row_count, .{ .tag = snapshot_search_tag, .clear_tag = snapshot_search_clear_tag, .placeholder = "Search snapshots" });
    var scroll = ds.scrollArea(@src()).expand(.both).draw();
    defer scroll.deinit();
    var list = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_3xs }, .{ .expand = .horizontal });
    defer list.deinit();
    var left = list_find.order(self.snapshot_search.text(), preview_pane.SnapshotRow, self.snapshot_rows[0..self.snapshot_row_count], snapshotEntry);
    const taken = self.snapshot_search.settle(left.count());
    var position: usize = 0;
    while (left.next()) |index| : (position += 1) {
        const row = &self.snapshot_rows[index];
        var entry = dvui.box(@src(), .{ .dir = .vertical, .gap = 0 }, .{
            .id_extra = index,
            .expand = .horizontal,
        });
        defer entry.deinit();
        self.snapshot_search.mark(position, entry.data());
        var button = ds.button(@src(), row.nameText())
            .variant(.ghost)
            .size(.sm)
            .expand(.horizontal)
            .gravityX(0)
            .disabled(row.broken);
        // One tag, on the first row only: a tag name may appear once a frame.
        if (position == 0) button = button.tag(snapshot_row_tag);
        const clicked = button.draw() or taken == position;
        if (row.detail_len > 0) {
            dvui.labelNoFmt(@src(), row.detailText(), .{ .ellipsize = true }, .{
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = if (row.broken) theme.destructive else theme_dvui.onGlass(.weak) },
                .expand = .horizontal,
                .padding = ds.paddingXY(theme.space_sm, 0),
                .margin = dvui.Rect.all(0),
            });
        }
        if (clicked and !row.broken) {
            self.show_snapshots = false;
            self.loadSnapshotNamed(row.nameText());
            return;
        }
    }
    if (position == 0) search_field.nothing(@src(), "snapshot", self.snapshot_search.text());
    theme_dvui.leftOut(@src(), "Not listed: {d} more in snapshots/ (this list goes by name).", self.snapshots_left_out);
}

/// **The time menu**, hung from the
/// Speed chip the way the `⋯` menu hangs from its own: the five speeds as
/// one row, then pause on error, play from here and restart from the last
/// checkpoint. Every row is an op call through the pane's own methods, so
/// a click, a chord and the agent's tool are one path.
pub fn drawTimeMenu(self: *PreviewPane, free: ds.PreviewFrameHandle, scene: ds.GlassSceneHandle) void {
    const theme = ds.tokens.current;
    const scale = dvui.windowNaturalScale();
    const rows: f32 = 4;
    const padding = layout.snapAt(theme.space_2xs, scale);
    // On the 4 px grid (`ui_lint.grid`), as the `⋯` menu is.
    const gap = layout.snapAt(theme.space_2xs, scale);
    const margin = layout.snapAt(theme.space_2xs, scale);
    const width = @min(time_menu_width, free.bounds.w);
    const height = rows * layout.control_height + (rows - 1) * gap + 2 * padding + glassEdges(scale);
    var left = free.bounds.x + margin;
    if (Tool.speed.tagName()) |named| {
        if (dvui.tagGet(named)) |tagged| left = dvui.windowRectScale().rectFromPhysical(tagged.rect).x;
    }
    const right_edge = free.bounds.x + free.bounds.w - width - margin;
    left = @max(free.bounds.x + margin, @min(left, @max(free.bounds.x + margin, right_edge)));
    var sheet = ds.glass(@src())
        .rect(.{ .x = layout.snapAt(left, scale), .y = layout.snapAt(free.bounds.y + margin, scale), .w = width, .h = height })
        .scene(scene)
        .gap(gap)
        .padding(padding)
        .radius(theme.radius_md)
        .tag(time_menu_tag)
        .draw();
    defer sheet.deinit();
    // A key opened it (F1, a chip pressed with Enter): the keyboard goes
    // with it (`theme_dvui.focusGlassOnPress`).
    theme_dvui.focusGlassOnPress(sheet);

    const session = self.scene.session;
    {
        var speeds = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{ .expand = .horizontal });
        defer speeds.deinit();
        var picked: ?f32 = null;
        for (time_controls.presets, speed_tags, 0..) |preset, speed_tag, index| {
            var label_buffer: [16]u8 = undefined;
            const current = @abs(session.time_scale - preset) < 1e-4;
            const clicked = layout.button(@src(), time_controls.label(&label_buffer, preset), if (current) .outlined else .ghost)
                .expand(.horizontal)
                .idExtra(index)
                .tag(speed_tag)
                .draw();
            if (clicked) picked = preset;
        }
        if (picked) |preset| {
            self.show_time_menu = false;
            self.setSpeed(preset);
            return;
        }
    }
    const pausing = session.pause_on_error;
    if (self.timeRow(@src(), "Pause on error", "time_pause_on_error", if (pausing) ds.icons.square_check else ds.icons.square, pause_on_error_tag)) {
        self.show_time_menu = false;
        self.togglePauseOnError();
        return;
    }
    if (self.timeRow(@src(), "Play from here", "time_play_here", ds.icons.locate_fixed, play_here_tag)) {
        self.show_time_menu = false;
        self.playFromHere();
        return;
    }
    if (self.timeRow(@src(), "Restart from the last checkpoint", "time_restart", ds.icons.history, restart_tag)) {
        self.show_time_menu = false;
        self.restartFromCheckpoint();
    }
}

pub fn timeRow(self: *PreviewPane, src: std.builtin.SourceLocation, text: []const u8, comptime name: [:0]const u8, icon: []const u8, tag_name: []const u8) bool {
    _ = self;
    return layout.button(src, text, .ghost)
        .icon(name, icon)
        .iconFirst()
        .expand(.horizontal)
        .gravityX(0)
        .tag(tag_name)
        .draw();
}
