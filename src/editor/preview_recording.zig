//! **Record, over the picture** (docs/EDITOR.md → "Record a video"): the red
//! control in the tool bar while a recording runs, the notice that comes up when
//! it ends, and Watch, which plays it again in the preview. The recording itself
//! is `recorder.zig`'s, its video `recordings.zig`'s, and what the notice shows
//! is `recording_card.zig`'s, the same as the chat's card.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const motion = @import("motion.zig");
const theme_dvui = @import("theme_dvui.zig");
const recordings = @import("recordings.zig");
const recording_card = @import("recording_card.zig");
const preview_pane = @import("preview_pane.zig");
const shortcuts = @import("shortcuts.zig");
const replay_watch = @import("../ops/replay_watch.zig");
const log = @import("../util/log.zig").scoped(.preview);

const PreviewPane = preview_pane.PreviewPane;

/// The notice, by name, and its buttons.
pub const notice_tag = "preview-recording-notice";
pub const notice_tags: recording_card.Tags = .{
    .watch = "preview-recording-watch",
    .show = "preview-recording-show",
    .attach = "preview-recording-attach",
    .make = "preview-recording-make",
    .corner = "preview-recording-close",
    .progress = "preview-recording-progress",
};
/// The line over the picture while a recording is watched.
pub const watching_tag = "preview-recording-watching";

/// How long the notice stays once its video is there (or will not be), and how
/// long a line with nothing to press does. It never goes while one is made.
const notice_seconds: f32 = 120;
const words_seconds: f32 = 8;

const notice_width: f32 = 420;
const still_width: f32 = 160;
/// Below this the notice has a smaller picture.
const narrow_width: f32 = 380;
const narrow_still: f32 = 96;

/// The width of the tool bar's slot while a recording runs.
pub const recording_slot_width: f32 = 92;

/// What the notice over the picture says: a recording, or a line about one
/// that was not kept.
pub const Notice = struct {
    open: bool = false,
    item: ?*recordings.Item = null,
    text_buffer: [160]u8 = undefined,
    text_len: usize = 0,
    /// Seconds until it goes by itself.
    left: f32 = 0,

    pub fn text(self: *const Notice) []const u8 {
        return self.text_buffer[0..self.text_len];
    }

    pub fn show(self: *Notice, item: *recordings.Item) void {
        self.* = .{ .open = true, .item = item, .left = notice_seconds };
    }

    pub fn say(self: *Notice, words: []const u8) void {
        self.* = .{ .open = true, .left = words_seconds };
        self.text_len = @min(words.len, self.text_buffer.len);
        @memcpy(self.text_buffer[0..self.text_len], words[0..self.text_len]);
    }
};

/// Once a frame: the running recording's picture, the videos, the notice's
/// time, and a watched recording's end.
pub fn stepRecordings(self: *PreviewPane, dt: f32) void {
    const session = self.scene.session;
    const shelf = &self.recordings;
    if (self.recorder.isRecording()) shelf.follow(session, self.recorder.length(session));
    shelf.step(session);
    if (shelf.takeWatch()) |item| watchRecording(self, item);
    if (session.watching) |*watch| {
        if (watch.over) self.scene.stop();
    }
    const notice = &self.recording_notice;
    if (!notice.open) return;
    const busy = if (notice.item) |item| item.state == .waiting or item.state == .making else false;
    if (busy) {
        notice.left = notice_seconds;
        // The percentage moves with nobody touching the window.
        dvui.refresh(null, @src(), null);
        return;
    }
    notice.left -= dt;
    if (notice.left <= 0) notice.open = false;
}

/// **Watch**: play `item` in the preview with its own input. Stop, Esc or its
/// last frame brings the scene and the notice back.
pub fn watchRecording(self: *PreviewPane, item: *recordings.Item) void {
    self.stopPlay();
    self.trackPlayState();
    self.flushCheckpoint();
    replay_watch.start(self.scene.session, item.path) catch |err| {
        log.err("watch {s}: {s}", .{ item.path, @errorName(err) });
        self.recording_notice.say(switch (err) {
            error.NotFound => "That recording's file is not there any more",
            error.InvalidJson => "That recording is not one this zigame can read",
            else => "The recording could not be played (see the log drawer)",
        });
        return;
    };
    self.trackPlayState();
    self.watched = item;
}

/// Play started (the notice is about the last run) or stopped (a watched
/// recording's notice comes back). `trackPlayState` calls it on the change.
pub fn notePlayChange(self: *PreviewPane, playing: bool) void {
    if (playing) {
        self.recording_notice.open = false;
    } else if (self.watched) |item| {
        self.watched = null;
        self.recording_notice.show(item);
    }
}

/// The tool bar's Record while a recording runs: a square to stop with, on
/// red, and how long it has run. True when it was pressed.
pub fn drawRecordingChip(self: *PreviewPane, id_extra: usize) bool {
    const theme = ds.tokens.current;
    const height = layout.snap(theme.chrome_chip_size);
    const width = layout.snap(recording_slot_width);
    var chip: dvui.ButtonWidget = undefined;
    chip.init(@src(), .{}, .{
        .id_extra = id_extra,
        .min_size_content = .{ .w = width, .h = height },
        .max_size_content = .{ .w = width, .h = height },
        .padding = .{},
        .margin = .{},
        .background = true,
        .corners = dvui.CornerRect.round(theme.radius_sm),
        .color_fill = .{ .color = theme.dangerSoft() },
        .color_fill_hover = .{ .color = theme.dangerSoftHover() },
        .color_fill_press = .{ .color = theme.dangerSoftHover() },
        .tag = preview_pane.Tool.record.tagName(),
    });
    chip.processEvents();
    chip.drawBackground();
    chip.drawFocus();
    const rect = chip.data().borderRectScale().r;
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_2xs) }, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
        defer row.deinit();
        const side = layout.snap(10);
        var square = dvui.box(@src(), .{}, .{
            .min_size_content = .{ .w = side, .h = side },
            .max_size_content = .{ .w = side, .h = side },
            .background = true,
            .color_fill = .{ .color = theme.onDangerSoft() },
            .corners = dvui.CornerRect.round(layout.snap(2)),
            .gravity_y = 0.5,
        });
        square.deinit();
        var clock_buffer: [24]u8 = undefined;
        var buffer: [32]u8 = undefined;
        const clock = recording_card.clock(&clock_buffer, self.recorder.length(self.scene.session));
        dvui.labelNoFmt(@src(), std.fmt.bufPrint(&buffer, "Stop {s}", .{clock}) catch "Stop", .{}, .{
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme.onDangerSoft() },
            .padding = .{},
            .gravity_y = 0.5,
        });
    }
    const pressed = chip.clicked();
    chip.deinit();
    var tip_buffer: [64]u8 = undefined;
    var key_buffer: [16]u8 = undefined;
    const tip = std.fmt.bufPrint(&tip_buffer, "Stop recording ({s})", .{shortcuts.chordText(&key_buffer, .toggle_record)}) catch "Stop recording";
    ds.tooltip(@src(), rect).text(tip).draw();
    return pressed;
}

/// The notice, at the bottom of the picture: nothing it covers is under the
/// tool bar's menus, and a game's own words are mostly along the top.
pub fn drawRecordingNotice(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    const notice = &self.recording_notice;
    const shown = motion.present("recording_notice", notice.open, .menu) orelse return;
    const fade = ds.appear(shown);
    defer fade.end();
    const theme = ds.tokens.current;
    const margin = layout.snap(theme.space_md);
    const padding = layout.snap(theme.space_md);
    const width = layout.snap(@min(notice_width, free.w - 2 * margin));
    const inner = width - 2 * (padding + theme.border_width);
    if (inner < 120) return;
    const look: recording_card.Look = .{
        .width = inner,
        .still_width = if (width < narrow_width) narrow_still else still_width,
        .corner = .{ .icon = ds.icons.x, .tip = "Close (Esc)" },
        .tags = notice_tags,
    };
    const words_width = layout.snap(inner - layout.control_height - layout.snap(theme.space_sm));
    const body = if (notice.item) |item| recording_card.height(look, item) else @max(layout.control_height, recording_card.wordsHeight(notice.text(), words_width));
    const height = layout.snapUp(body + 2 * (padding + theme.border_width));
    var panel = ds.glass(@src())
        .rect(.{
            .x = layout.snap(free.x + (free.w - width) / 2),
            .y = layout.snap(free.y + free.h - margin - height + ds.anim.Appear.offset(shown.phase) / 2),
            .w = width,
            .h = height,
        })
        .scene(scene)
        .tag(notice_tag)
        .padding(padding)
        .radius(theme.radius_md)
        .draw();
    defer panel.deinit();
    // While the game goes on (Record pressed again, not Stop) its keys are the
    // game's; stopped, a notice a key brought up is on the keyboard's way.
    if (self.scene.playState() == .stopped) theme_dvui.focusGlassOnPress(panel);
    const item = notice.item orelse {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .both });
        defer row.deinit();
        // A width of its own: the words would take the row, and the ✕ with it.
        var side = dvui.box(@src(), .{}, .{ .min_size_content = .{ .w = words_width, .h = 0 }, .max_size_content = .width(words_width), .gravity_y = 0.5 });
        theme_dvui.words(@src(), notice.text(), .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = theme.text_primary }, .padding = .{} });
        side.deinit();
        if (ds.iconButton(@src(), "recording_close", ds.icons.x).variant(.ghost).size(.sm).gravityY(0.5).tag(notice_tags.corner.?).draw()) notice.open = false;
        return;
    };
    const pressed = recording_card.draw(@src(), item, look, 0) orelse return;
    // On its way out it is drawn, and takes nothing.
    if (!notice.open) return;
    switch (pressed) {
        .watch => self.recordings.watch = item,
        .show => self.recordings.show(self.scene.session, item),
        .attach => self.recordings.attach = item,
        .make => self.recordings.make(item),
        .corner => notice.open = false,
    }
}

/// While a recording is watched: what is on the picture is not the person's
/// play, how far it is, and how to end it.
pub fn drawWatching(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    const session = self.scene.session;
    const shown = motion.present("recording_watching", session.watching != null, .menu) orelse return;
    const watch = if (session.watching) |*value| value else return;
    const fade = ds.appear(shown);
    defer fade.end();
    const theme = ds.tokens.current;
    var now_buffer: [24]u8 = undefined;
    var all_buffer: [24]u8 = undefined;
    const all = recording_card.clock(&all_buffer, watch.last_frame + 1);
    const now = recording_card.clock(&now_buffer, @min(session.frame, watch.last_frame));
    var tail_buffer: [80]u8 = undefined;
    const tail = if (watch.recorded_on.len > 0)
        std.fmt.bufPrint(&tail_buffer, "recorded on zigame {s}, so it may differ", .{watch.recorded_on}) catch "it may differ"
    else if (watch.project_changed)
        "the project has changed since, so it may differ"
    else
        "Esc or Stop ends it";
    const font = ds.fontMedium(theme.font_size_md);
    const gap = layout.snap(theme.space_2xs);
    const side = layout.snap(theme.space_md);
    const edges = theme.icon_sm + gap + 2 * (side + theme.border_width);
    // A narrow pane leaves out what the picture shows, then why it may differ
    // (its card says that): the clock and the rest are whole.
    const differs = watch.recorded_on.len > 0 or watch.project_changed;
    var buffer: [160]u8 = undefined;
    var text: []const u8 = "";
    var words_width: f32 = 0;
    for ([_][2][]const u8{
        .{ "Watching the recording ", tail },
        .{ "", tail },
        .{ "", if (differs) "it may differ" else tail },
    }) |ends| {
        text = std.fmt.bufPrint(&buffer, "{s}{s} / {s} · {s}", .{ ends[0], now, all, ends[1] }) catch "Watching the recording";
        // As wide as the widest digits make its clock, so it stands still while
        // that runs (a 1 is narrower than a 0) and its end is never cut.
        var widest_buffer: [160]u8 = undefined;
        const widest = widest_buffer[0..text.len];
        for (widest, text, 0..) |*wide, letter, at| wide.* = if (at + ends[1].len < text.len and std.ascii.isDigit(letter)) '0' else letter;
        words_width = layout.snapUp(font.textSize(widest).w);
        if (words_width + edges <= free.w) break;
    }
    const width = @min(free.w, words_width + edges);
    const height = layout.control_height + 2 * theme.space_2xs;
    var panel = ds.glass(@src())
        .rect(.{
            .x = layout.snap(free.x + (free.w - width) / 2),
            .y = layout.snap(free.y + theme.space_md - ds.anim.Appear.offset(shown.phase) / 2),
            .w = width,
            .h = height,
        })
        .scene(scene)
        .tag(watching_tag)
        .padding(0)
        .radius(height / 2)
        .draw();
    defer panel.deinit();
    var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{ .expand = .both, .padding = .{ .x = side, .w = side } });
    defer line.deinit();
    ds.icon(@src(), ds.Source.namedIcon("watching", ds.icons.video)).style(.accent).size(.sm).gravityY(0.5).draw();
    // Cut only in a pane too narrow for the shortest of them.
    theme_dvui.oneLine(@src(), text, .{ .align_y = 0.5 }, .{
        .font = font,
        .color_text = .{ .color = theme.text_primary },
        .padding = .{},
        .expand = .horizontal,
        .gravity_y = 0.5,
    });
}
