//! **The status strip** under the picture (play state, notices, the sound and network
//! pills, the perf line), the perf table and the log drawer.
//!
//! Methods of `PreviewPane`, re-declared on it (`preview_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const motion = @import("motion.zig");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const shortcuts = @import("shortcuts.zig");
const help_menu = @import("help_menu.zig");
const bench = @import("../harness/bench.zig");
const console_mod = @import("console.zig");
const frame_readout = @import("frame_readout.zig");
const harness_cards = @import("harness_cards.zig");
const context_mod = @import("context.zig");
const Context = context_mod.Context;
const preview_pane = @import("preview_pane.zig");
const PreviewPane = preview_pane.PreviewPane;
const drawer_height = preview_pane.drawer_height;
const notice_seconds = preview_pane.notice_seconds;
const notice_share = preview_pane.notice_share;
const notice_bytes = preview_pane.notice_bytes;
const NowPlaying = preview_pane.NowPlaying;
const sound_pill_tag = preview_pane.sound_pill_tag;
const net_pill_tag = preview_pane.net_pill_tag;
const logs_toggle_tag = preview_pane.logs_toggle_tag;
const errors_tag = preview_pane.errors_tag;
const log_all_tag = preview_pane.log_all_tag;
const log_list_tag = preview_pane.log_list_tag;
const log_latest_tag = preview_pane.log_latest_tag;
/// What stands over the log in its drawer.
const log_over_tag = "preview.log-over";
const log_drawer_tag = "preview.log-drawer";
/// "merging <lane>…" with its spinner, while a merge runs off the frame.
pub const merging_tag = "preview.merging";

/// Rebuild the perf line every `harness_cards.perf_interval_frames`
/// simulated frames. `Session.timings` is always accumulating (it is what
/// `bench` reads), so this is a read and a `bufPrint` twice a second and
/// nothing at all on every other frame.
/// A budget preset pressed on the perf overlay: the same `set_perf_settings`
/// op the CLI and the agent's tool call, and one direct edit — so the
/// change is a checkpoint Undo can take back.
pub fn setFrameBudget(self: *PreviewPane, milliseconds: f64) void {
    var json_buffer: [48]u8 = undefined;
    const json = std.fmt.bufPrint(&json_buffer, "{{\"budget_ms\":{d:.1}}}", .{milliseconds}) catch return;
    self.scene.session.ops().setPerfSettings(json) catch |err| {
        self.setNotice(switch (err) {
            error.InvalidField => "That frame budget was refused",
            else => "The frame budget was not saved",
        });
        return;
    };
    var caption_buffer: [48]u8 = undefined;
    self.recordDirectEdit(std.fmt.bufPrint(&caption_buffer, "Frame budget {d:.1} ms", .{milliseconds}) catch "Changed the frame budget");
}

pub fn updatePerfLine(self: *PreviewPane) void {
    const timings = &self.scene.session.timings;
    if (timings.frames < self.perf_frames) self.perf_frames = 0; // a scene load reset them
    // Nothing has been simulated: the session only ticks while playing, so
    // a stopped editor has no frame time to report and the strip says
    // nothing rather than "0.0 ms", which would be a lie about a game that
    // is not running.
    if (timings.frames == 0) {
        self.perf_len = 0;
        self.perf_warm = false;
        return;
    }
    if (self.perf_len != 0 and timings.frames - self.perf_frames < harness_cards.perf_interval_frames) return;
    self.perf_frames = timings.frames;
    self.perf_len = harness_cards.writePerfLine(&self.perf_text, timings).len;
    self.perf_warm = harness_cards.overBudgetOf(timings, self.scene.session.perf.budget_ms);
}

/// The help button's menu, over the strip, and what was picked in it.
pub fn drawHelpMenu(self: *PreviewPane) void {
    const item = help_menu.draw(self.help_anchor, &self.show_help_menu) orelse return;
    switch (item) {
        .features => self.openFeatures(""),
        .tour => self.tour_requested = .basics,
        .shortcuts => self.openSheet(.shortcuts),
        .docs, .problem => openPage(self, item.page().?),
    }
}

/// Open `page` in the person's browser: they pressed a button that says so.
fn openPage(self: *PreviewPane, page: []const u8) void {
    self.opened_page = page;
    if (builtin.is_test) return;
    if (dvui.openURL(.{ .url = page })) return;
    var buffer: [notice_bytes]u8 = undefined;
    self.setNotice(std.fmt.bufPrint(&buffer, "The browser did not open: {s}", .{page}) catch "The browser did not open.");
}

/// A one-line note in the status strip, for a few seconds.
pub fn setNotice(self: *PreviewPane, text: []const u8) void {
    const length = @min(text.len, self.notice.len);
    @memcpy(self.notice[0..length], text[0..length]);
    self.notice_len = length;
    self.notice_at = self.scene.session.elapsed;
    self.notice_run = self.scene.session.runs;
}

/// The note while it is current: `notice_seconds` of play time, in the run
/// it was made in. A Play begins another run, which ends every note before
/// it; a Stop or a scene reload puts the clock back to 0, which ends a note
/// made while playing. So "Paused on frame 157: a script error" does not
/// outlive the run that paused (Run 9: it stayed up through every later play
/// and every Stop).
pub fn shownNotice(self: *const PreviewPane) ?[]const u8 {
    const session = self.scene.session;
    if (self.notice_len == 0 or session.runs != self.notice_run) return null;
    const age = session.elapsed - self.notice_at;
    if (age < 0 or age >= notice_seconds) return null;
    return self.notice[0..self.notice_len];
}

pub fn drawStatusStrip(self: *PreviewPane, ctx: *Context) void {
    const theme = ds.tokens.current;
    var strip = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
        .expand = .horizontal,
        // One control height, like every other row of the editor: 26 is
        // neither the height of the buttons in it nor a whole number of
        // physical pixels at 175 %.
        .min_size_content = .{ .w = 0, .h = layout.control_height },
        // `preview_inset`, not `space_md`: the strip's text lines up with
        // the PICTURE's left edge above it, which is the only vertical line
        // this pane has. It used to start four pixels further in, which
        // `ui_lint.column` reports against the frame's own gutter and which
        // a person reads as two columns that nearly agree (found on the
        // live drive at 175 %, 2026-09-05).
        .padding = ds.paddingXY(layout.snap(theme.preview_inset), 0),
        .background = true,
        .color_fill = .{ .color = theme.surface_1 },
        .border = .{ .y = layout.snap(theme.border_width) },
        .color_border = .{ .color = theme.border_subtle },
    });
    defer strip.deinit();

    // **Right to left, and first.** A box packs its children in the order
    // they are drawn, and the one drawn last is the one that loses when
    // the row is short — which was the `logs` toggle: cut to "L…" beside
    // "Changed widget anchor" and pushed out of the strip for the whole of
    // Play at 1280x720 and 175 % (live drive, 2026-09-24). So the controls
    // are drawn FIRST, packed from the right edge (`gravity_x = 1`), and
    // are always whole; the words are drawn after them into what is left,
    // and they are what give way — by eliding, never by vanishing.
    const chevron: []const u8 = if (self.show_logs) ds.icons.chevron_down else ds.icons.chevron_up;
    var logs_tip: [32]u8 = undefined;
    var logs_key: [16]u8 = undefined;
    const logs_clicked = logs: {
        var wrap = dvui.box(@src(), .{}, .{ .gravity_x = 1, .gravity_y = 0.5 });
        const wrap_rect = wrap.data().rectScale().r;
        const clicked = layout.button(@src(), "logs", .ghost).icon("logs_chevron", chevron).tag(logs_toggle_tag).draw();
        wrap.deinit();
        const key = shortcuts.chordText(&logs_key, .toggle_logs);
        ds.tooltip(@src(), wrap_rect).text(std.fmt.bufPrint(&logs_tip, "Logs ({s})", .{key}) catch "Logs").draw();
        break :logs clicked;
    };
    if (logs_clicked) {
        self.show_logs = !self.show_logs;
        // Opened from here it is the log; the per-system table belongs to
        // the perf line that asked for it.
        self.log_view = .all;
        if (!self.show_logs) self.show_perf_table = false;
    }

    {
        var wrap = dvui.box(@src(), .{}, .{ .gravity_x = 1, .gravity_y = 0.5 });
        const wrap_rect = wrap.data().rectScale().r;
        const clicked = ds.iconButton(@src(), "help", ds.icons.circle_question_mark)
            .variant(if (self.show_help_menu) .accent_ghost else .ghost)
            .size(.sm)
            .tag(help_menu.button_tag)
            .draw();
        wrap.deinit();
        self.help_anchor = .cast(dvui.windowRectScale().rectFromPhysical(wrap_rect));
        if (!self.show_help_menu) ds.tooltip(@src(), wrap_rect).text("Help").draw();
        if (clicked) self.show_help_menu = !self.show_help_menu;
    }

    // **A lane is being merged into main** (docs/HISTORY.md → "Merging"): git
    // works off the frame, so the strip says which lane until it commits.
    // Before the notice: a long notice must not push it out of the row.
    if (self.scene.session.merges.merging()) |lane| {
        var merging = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
            .gravity_x = 1,
            .gravity_y = 0.5,
            .tag = merging_tag,
        });
        defer merging.deinit();
        var spin = dvui.box(@src(), .{}, .{ .gravity_y = 0.5 });
        ds.loader(@src()).size(.sm).draw();
        spin.deinit();
        var merging_buffer: [96]u8 = undefined;
        dvui.labelNoFmt(@src(), std.fmt.bufPrint(&merging_buffer, "merging {s}…", .{lane}) catch "merging…", .{}, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.text_muted },
            .gravity_y = 0.5,
        });
    }

    // What the last direct edit did, for a few seconds — the same words the
    // checkpoint and the agent's context got. At most `notice_share` of the
    // row, elided past it, so a long caption cannot take the status line's
    // room as well as its own.
    //
    // It fades in, and out once its time is up (docs/EDITOR.md → "Motion"):
    // the words stay in `notice` until the next one. A new note fades in
    // again, keyed by when it was made.
    const notice_key: usize = @truncate(@as(u64, @bitCast(self.notice_at)));
    if (motion.presentKeyed("notice", notice_key, self.shownNotice() != null, .menu)) |shown| {
        const fade = ds.appear(shown);
        defer fade.end();
        dvui.labelNoFmt(@src(), self.notice[0..self.notice_len], .{ .ellipsize = true }, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.accent },
            .gravity_x = 1,
            .gravity_y = 0.5,
            .max_size_content = .width(strip.data().contentRect().w * notice_share),
        });
    }

    // A checkpoint is owed. It costs 131 ms of git, so it waits for the
    // burst to end (`PendingCheckpoint`) — and while it does, the strip
    // says so, because "is my work saved" is not a question a person
    // should have to answer by opening the history.
    if (self.pending.isPending()) {
        dvui.labelNoFmt(@src(), "saving…", .{}, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.text_muted },
            .gravity_x = 1,
            .gravity_y = 0.5,
            .padding = ds.paddingXY(theme.space_2xs, 0),
        });
    }

    // **Something is coming out of the speakers.** The mixer is the one
    // part of a running game with nothing on screen: a `Music` that never
    // started, a bus turned to zero and a clip that failed to load all
    // look identical. The pill appears while anything is playing and names
    // the loudest track, so "is the music on" is answered by looking
    // (docs/AUDIO.md → "The strip says what is playing").
    if (self.nowPlaying()) |playing| {
        var sound_buffer: [96]u8 = undefined;
        const sound_text = if (playing.track.len > 0)
            std.fmt.bufPrint(&sound_buffer, "{s}", .{std.fs.path.basename(playing.track)}) catch "sound"
        else
            "sound";
        // `gravityY(0.5)` like every other child of the strip: a pill that
        // takes the row's whole height is not on the centre line the label
        // beside it sits on (`ui_lint.row_centre`). The wrap is what packs
        // it from the right; the pill has no horizontal gravity of its own.
        var pill_wrap = dvui.box(@src(), .{}, .{ .gravity_x = 1, .gravity_y = 0.5 });
        ds.pill(@src(), sound_text)
            .tone(.accent)
            .icon("sound_playing", ds.icons.volume_2)
            .tag(sound_pill_tag)
            .gravityY(0.5)
            .draw();
        pill_wrap.deinit();
    }

    // **A match is live** (docs/NETWORKING.md): who is in, the round trip
    // and what the sync model had to do — the numbers `net_status`
    // answers, in a pill, while `zigame net host` / `join` runs on this
    // session. Small on purpose: players, the trip, rollbacks or stalls.
    var net_buffer: [64]u8 = undefined;
    if (self.netSummary(&net_buffer)) |net_text| {
        var net_wrap = dvui.box(@src(), .{}, .{ .gravity_x = 1, .gravity_y = 0.5 });
        ds.pill(@src(), net_text)
            .tone(if (self.scene.session.net_live.?.stopped) .danger else .accent)
            .icon("net_live", ds.icons.globe)
            .tag(net_pill_tag)
            .gravityY(0.5)
            .draw();
        net_wrap.deinit();
    }

    // "Reset on Play": the errors since the last Play or
    // scene reload (`Session.log_mark`); the drawer keeps every line.
    const session = self.scene.session;
    const errors = log_buffer.errorsSince(session.log_mark);
    const status_icon: []const u8 = if (errors == 0) ds.icons.check else ds.icons.triangle_alert;
    ds.icon(@src(), ds.Source.namedIcon("status", status_icon))
        .style(if (errors == 0) .accent else .danger)
        .size(.sm)
        .gravityY(0.5)
        .draw();

    var error_buf: [24]u8 = undefined;
    const error_text: []const u8 = switch (errors) {
        0 => "no errors",
        1 => "1 error",
        else => std.fmt.bufPrint(&error_buf, "{d} errors", .{errors}) catch "errors",
    };
    // Hot reload: "scene reloaded: scenes/main.json" for a few seconds after
    // the session picked up an edit on disk (the log drawer keeps the line).
    if (session.reloads != self.seen_reloads) {
        self.seen_reloads = session.reloads;
        self.reload_seen_at = ctx.now;
    }
    var reload_buf: [64]u8 = undefined;
    const reload_text: []const u8 = if (ctx.now - self.reload_seen_at < 4.0)
        std.fmt.bufPrint(&reload_buf, " · scene reloaded: {s}", .{session.scene_path orelse "scene"}) catch " · scene reloaded"
    else
        "";
    var text_buf: [160]u8 = undefined;
    // The frame rate is its own label, ahead of the words: one second's
    // mean, rewritten at most twice a second, in the words' own face but in
    // room kept for its widest text, so nothing after it moves as it changes
    // (`frame_readout.zig`). Fed once a frame, on the settle pass.
    if (ctx.settle_pass) self.frame_readout.add(ctx.dt, ctx.fps, ctx.frame_ms);
    var readout_buf: [32]u8 = undefined;
    // The editor's own frame time is dropped once the perf line is up:
    // two millisecond numbers side by side, one the window's and one the
    // simulation's, read as a contradiction rather than as two facts.
    const readout = if (self.perf_len > 0)
        self.frame_readout.fpsText(&readout_buf)
    else
        self.frame_readout.text(&readout_buf);
    const text = std.fmt.bufPrint(&text_buf, "· {d} entities · {s}{s}", .{
        self.scene.entityCount(),
        error_text,
        reload_text,
    }) catch "…";
    // Everything left of the controls: the status line and the perf line
    // share whatever room the row still has. The status line asks for at
    // most that room, so it elides rather than overflows.
    var words = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
        .expand = .horizontal,
        .gravity_y = 0.5,
    });
    defer words.deinit();
    // The cap is on the label's CONTENT; its padding comes on top.
    const status_padding = dvui.LabelWidget.defaults.paddingGet();
    const status_font = ds.font(theme.font_size_md);
    const room = words.data().contentRect().w;
    var status_room = @max(0, room - status_padding.x - status_padding.w);
    // The readout is a label of its own only where the whole line fits
    // beside it, with a physical pixel to spare for rounding. Narrower, the
    // line is one label again, unpadded, that elides from its end.
    var unpadded_buf: [32]u8 = undefined;
    const readout_words = frame_readout.unpadded(readout, &unpadded_buf);
    const readout_width = @max(
        status_font.textSize(frame_readout.widest(self.perf_len == 0)).w,
        status_font.textSize(readout_words).w,
    );
    const readout_alone = readout_width + status_padding.x;
    const split = readout.len > 0 and
        readout_alone + status_font.textSize(text).w + status_padding.x + status_padding.w + 2 / dvui.windowNaturalScale() <= room;
    var joined_buf: [200]u8 = undefined;
    const shown = if (split or readout.len == 0)
        text
    else
        std.fmt.bufPrint(&joined_buf, "{s} {s}", .{ readout_words, text }) catch text;
    var line = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5 });
    if (split) {
        // It keeps its left padding and gives up its right one: the words
        // follow it as one line ("60 fps · 16.7 ms · 12 entities"). What it
        // took is read back, not estimated, so the words' cap is exact.
        var readout_label: dvui.LabelWidget = undefined;
        // Right-aligned in its room, beside the words.
        readout_label.initNoFmt(@src(), readout_words, .{ .align_x = 1 }, .{
            .font = status_font,
            .min_size_content = .{ .w = readout_width },
            .color_text = .{ .color = theme.text_secondary },
            .gravity_y = 0.5,
            .padding = .{ .x = status_padding.x, .y = status_padding.y, .w = 0, .h = status_padding.h },
        });
        readout_label.draw();
        status_room = @max(0, status_room - readout_label.data().rect.w);
        readout_label.deinit();
    }
    // With errors to show, the line is the way to them: a click opens the
    // drawer on this run's errors (the `logs` toggle opens the whole log).
    var status_wrap = dvui.box(@src(), .{}, .{ .gravity_y = 0.5, .tag = if (errors > 0) errors_tag else null });
    dvui.labelNoFmt(@src(), shown, .{ .ellipsize = true }, .{
        .font = status_font,
        .color_text = .{ .color = theme.text_secondary },
        .gravity_y = 0.5,
        .max_size_content = .width(status_room),
    });
    const errors_clicked = errors > 0 and dvui.clickedEx(status_wrap.data(), .{ .hover_cursor = .hand }) != null;
    status_wrap.deinit();
    line.deinit();
    if (errors_clicked) {
        self.show_logs = true;
        self.log_view = .run_errors;
        self.show_perf_table = false;
    }

    // The perf line: frame ms, the worst frame and the two costliest
    // systems, from the same `Session.timings` `bench` reads. Rebuilt every
    // `harness_cards.perf_interval_frames` frames into a fixed buffer, so
    // this is a label over bytes that already exist. Warm when the frame is
    // over the 60 fps budget; clicking it opens the log drawer on the full
    // per-system table.
    if (self.perf_len > 0) {
        var perf_wrap = dvui.box(@src(), .{}, .{
            .expand = .horizontal,
            .gravity_y = 0.5,
            .padding = ds.paddingXY(theme.space_sm, 0),
        });
        // Ellipsized, never shortened: the line says the same thing at
        // every pane width and only its tail is ever cut (the full
        // per-system table is one click away, in the log drawer).
        dvui.labelNoFmt(@src(), self.perf_text[0..self.perf_len], .{ .ellipsize = true }, .{
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = if (self.perf_warm) theme.destructive else theme.text_muted },
            .gravity_y = 0.5,
            .expand = .horizontal,
        });
        // `clickedEx` answers with the event that clicked (or null), and
        // is called AFTER the label so the box does not claim the event
        // before its own child had a chance at it.
        const clicked = dvui.clickedEx(perf_wrap.data(), .{ .hover_cursor = .hand }) != null;
        perf_wrap.deinit();
        if (clicked) {
            self.show_perf_table = true;
            self.show_logs = true;
        }
    }
}

/// **What the mixer has on right now**, or null when it is silent.
///
/// `musicPlaying` names the loudest track; a one-shot (a coin, a footstep)
/// has no name worth showing, so it lights the pill without one. A session
/// with no audio engine is silent by definition.
///
/// ⚠ **Not `soundCount()`.** That counts the sound objects `AudioSource`
/// components own, playing or not — the sandbox scene has one on its
/// sphere, so the pill lit in EDIT MODE with nothing audible and the lint
/// gained a finding for a pill that should not have been on screen at all
/// (2026-09-06). What is asked here is "is anything audible", which is the
/// music's gain and the one-shots in flight. The gap this leaves is a
/// LOOPING `AudioSource` with no music: the pill stays dark for it, which
/// is the quiet failure rather than the loud one.
/// **The live network session's line**, or null with none: `2/2 · 306 ms
/// · 12 rb` (rollback), `2/2 · 306 ms · 3 stalls` (lockstep), `2/2 · 306
/// ms · 4.1 cm` (a state-sync client: its largest correction), `waiting
/// 1/2` before the match starts, `left` after a peer went.
pub fn netSummary(self: *PreviewPane, buffer: []u8) ?[]const u8 {
    const live = self.scene.session.net_live orelse return null;
    const players = live.net.playerCount();
    if (live.stopped) return std.fmt.bufPrint(buffer, "net: {s}", .{live.noteText()}) catch "net: stopped";
    const driver = &(live.driver orelse {
        return std.fmt.bufPrint(buffer, "net: waiting {d}/{d}", .{ players, live.options.expected_players }) catch "net: waiting";
    });
    const stats = driver.stats();
    const rtt: u32 = @intFromFloat(@max(live.net.worstRttMs(), 0));
    return switch (driver.syncModel()) {
        .rollback => std.fmt.bufPrint(buffer, "net: {d}/{d} · {d} ms · {d} rb", .{ players, driver.players, rtt, stats.rollbacks }) catch "net",
        .lockstep => std.fmt.bufPrint(buffer, "net: {d}/{d} · {d} ms · {d} stalls", .{ players, driver.players, rtt, stats.stalls }) catch "net",
        // A client says how far its own player was corrected at most; the
        // host, how many of its clients' frames came late.
        .state_sync => if (live.net.role == .client)
            std.fmt.bufPrint(buffer, "net: {d}/{d} · {d} ms · {d:.1} cm", .{ players, driver.players, rtt, stats.sync.correction_max_cm }) catch "net"
        else
            std.fmt.bufPrint(buffer, "net: {d}/{d} · {d} ms · {d} late", .{ players, driver.players, rtt, stats.sync.late_inputs }) catch "net",
    };
}

pub fn nowPlaying(self: *PreviewPane) ?NowPlaying {
    const sound = self.scene.session.audio orelse return null;
    if (sound.musicPlaying()) |track| {
        if (track.gain > 0.001) return .{ .track = track.track };
    }
    if (sound.oneShotCount() > 0) return .{ .track = "" };
    return null;
}

/// One row per system, plus the frame total, the worst frame, the entity
/// count and allocations per frame: the same report `zigame bench` prints,
/// live. The gap between the systems' sum and the frame is the loop itself,
/// and it is left visible on purpose (docs/TESTING.md → "Performance").
pub fn drawPerfTable(self: *PreviewPane) void {
    const theme = ds.tokens.current;
    const timings = &self.scene.session.timings;
    var table = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .padding = ds.paddingXY(theme.space_md, theme.space_xs),
        // An explicit background: a bordered box with none makes dvui warn
        // ("forcing background on") and paint one of its own choosing.
        .background = true,
        .color_fill = .{ .color = theme.surface_1 },
        .border = .{ .h = 1 },
        .color_border = .{ .color = theme.border_subtle },
    });
    defer table.deinit();

    {
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer header.deinit();
        var head_buffer: [128]u8 = undefined;
        const head = std.fmt.bufPrint(&head_buffer, "{d} frames · {d:.3} ms/frame · worst {d:.3} ms", .{
            timings.frames,
            timings.frameMs(),
            timings.worstFrameMs(),
        }) catch "frame timings";
        {
            // First and from the right, so that a narrow pane cuts the words.
            var corner = dvui.box(@src(), .{}, .{ .gravity_x = 1, .gravity_y = 0.5 });
            defer corner.deinit();
            if (ds.button(@src(), "hide").variant(.ghost).size(.sm).draw()) self.show_perf_table = false;
        }
        theme_dvui.oneLine(@src(), head, .{}, .{
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = if (self.perf_warm) theme.destructive else theme.text_primary },
            .expand = .horizontal,
            .gravity_y = 0.5,
        });
    }
    // The rows' words start under the heading's.
    const row_padding: dvui.Rect = .{ .x = layout.text_inset, .w = layout.text_inset };
    inline for (@typeInfo(bench.System).@"enum".field_names, 0..) |name, index| {
        const system = @field(bench.System, name);
        var line_buffer: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buffer, "{s:<12}{d:.3} ms", .{ system.name(), timings.msPerFrame(system) }) catch system.name();
        dvui.labelNoFmt(@src(), line, .{}, .{
            .id_extra = index,
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme.text_secondary },
            // As wide as the table: as wide as its words, a number ended in "…".
            .expand = .horizontal,
            .padding = row_padding,
            .margin = dvui.Rect.all(0),
        });
    }
    // The counts a frame budget is really made of, under the split.
    var counts_buffer: [96]u8 = undefined;
    const counts = std.fmt.bufPrint(&counts_buffer, "{s:<12}{d}   ·   {d:.1} {s}", .{
        "entities",
        timings.entities,
        timings.allocationsPerFrame(),
        "allocations/frame",
    }) catch "";
    // The numbers come first: a narrow pane cuts the last word.
    theme_dvui.oneLine(@src(), counts, .{}, .{
        .font = ds.fontMono(theme.font_size_sm),
        .color_text = .{ .color = theme.text_muted },
        .expand = .horizontal,
        .padding = row_padding,
        .margin = dvui.Rect.all(0),
    });
}

/// The least of the log a drawer with much over its list still shows: three lines.
const least_list: f32 = 75;
/// How much of the pane the log drawer may take at most.
const drawer_share: f32 = 0.6;
/// The least of the picture beside the Inspect panel: a row of its tree, its
/// fields and its two buttons take 291 px of it (`drawer_layout.treeListHeight`).
const least_picture: f32 = 300;

/// **How tall the log drawer is**: `drawer_height`, and more only for what
/// stands over the list (the frame-time table, the watches), so that a table
/// asked for is whole and some of the log stays in view.
const LogRoom = struct {
    height: f32,
    /// What stands over the list may take this much; the rest of it scrolls.
    over: f32,

    fn of(self: *const PreviewPane) LogRoom {
        const asked = preview_pane.heightAsked(log_over_tag) orelse 0;
        const line = preview_pane.heightAsked(console_mod.row_tag) orelse layout.control_height;
        const wanted = @max(asked + line + least_list, held());
        const height = @max(drawer_height, layout.snap(@min(wanted, most(self))));
        // Rounded down, what fits was a pixel short at 175 % and got a scroll bar.
        return .{ .height = height, .over = layout.snapUp(height - line - least_list) };
    }

    /// The most it may take. What opens over the picture has the picture's
    /// height alone: the drawer is low while a sheet is up, and leaves the
    /// Inspect panel what it needs.
    fn most(self: *const PreviewPane) f32 {
        const sheet = self.sheetOpen() or self.sheet_frost > 0;
        // Its scrim keeps its last value once the lanes are gone: only the sheet counts.
        const merge = self.laneViewsShown() and self.merge_sheet.isOpen();
        if (sheet or merge) return drawer_height;
        const share = dvui.parentGet().data().contentRect().h * drawer_share;
        if (!self.drawer.visible()) return share;
        const picture = self.content_rect orelse return share;
        // The picture and the drawer have one room between them, however the
        // last frame parted it.
        const room = picture.h / dvui.windowNaturalScale() + (preview_pane.heightAsked(log_drawer_tag) orelse 0);
        return @min(share, room - least_picture);
    }

    /// The height it had, while the pointer is in it. A drawer that gets
    /// shorter takes what was clicked from under the pointer: after the cross
    /// of a watch, the strip's "logs" would be there.
    fn held() f32 {
        const last = dvui.tagGet(log_drawer_tag) orelse return 0;
        if (!last.rect.contains(dvui.currentWindow().mouse_pt)) return 0;
        return dvui.dataGet(null, last.id, "height", f32) orelse 0;
    }
};

/// The log drawer, with the full per-system frame-time table above the log
/// lines when it was opened by clicking the perf line. The table is the
/// same `Session.timings` `zigame bench` prints — the editor and the CLI
/// read one accumulator, so their numbers cannot disagree.
pub fn drawLogDrawer(self: *PreviewPane) void {
    const theme = ds.tokens.current;
    const room = LogRoom.of(self);
    var drawer = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = room.height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = room.height },
        .background = true,
        .color_fill = .{ .color = theme.surface_0 },
        .border = .{ .y = 1 },
        .color_border = .{ .color = theme.border_subtle },
        .tag = log_drawer_tag,
    });
    defer drawer.deinit();
    dvui.dataSet(null, drawer.data().id, "height", room.height);

    // The console's line stands under the log and is drawn first, from the
    // bottom: a box gives its room away in the order its children are drawn,
    // and a log of seven lines left none for the line that came last.
    if (self.console.drawInput(self.allocator, self.scene.session)) |edit| self.recordDirectEdit(edit.text());
    // The console's watches are over the log.
    if (self.show_perf_table or self.log_view == .run_errors or self.console.watch_count > 0) {
        var most = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .{ .w = dvui.max_float_safe, .h = room.over } });
        defer most.deinit();
        var scroll = ds.scrollArea(@src()).expand(.both).draw();
        defer scroll.deinit();
        var over = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .tag = log_over_tag });
        defer over.deinit();
        if (self.show_perf_table) self.drawPerfTable();
        if (self.log_view == .run_errors) drawRunErrors(self);
        self.console.drawWatches(self.scene.session);
    }

    // The list follows the newest line only while the person is at its
    // bottom: a wheel or a drag up stays put while new lines arrive, and the
    // "Jump to latest" button over the list's corner follows again
    // (`follow_scroll`). Drawn after the list, so it sits on top of it.
    var stack = dvui.overlay(@src(), .{ .expand = .both, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.list_viewport } });
    defer stack.deinit();
    defer if (!self.log_follow.following) {
        var corner = dvui.box(@src(), .{}, .{
            .gravity_x = 1,
            .gravity_y = 1,
            .margin = dvui.Rect.all(layout.snap(theme.space_md)),
        });
        defer corner.deinit();
        if (layout.button(@src(), "Jump to latest", .outlined)
            .icon("log_latest", ds.icons.arrow_down)
            .fillColor(theme.surface_2)
            .tag(log_latest_tag)
            .draw()) self.log_follow.jump();
    };

    // The log keeps its newest lines only: what left at the top since the last
    // frame takes the place being read up with it.
    const line_src = @src();
    var scroll = self.log_follow.open(@src(), 0, self.log_follow.lost(line_src, oldestLogLine()));
    defer scroll.deinit();

    // No gap: a label's own padding spaces the lines, and a 1 px gap put
    // every line after the first off the 4 px grid (`ui_lint.grid`) — seen
    // the first time a test filled the log, the console's.
    var list = dvui.box(@src(), .{ .dir = .vertical, .gap = 0 }, .{
        .expand = .horizontal,
        .padding = ds.paddingXY(theme.space_md, theme.space_xs),
        .tag = log_list_tag,
    });
    defer list.deinit();

    const run_errors = self.log_view == .run_errors;
    const from = self.scene.session.log_mark.seq;
    const snapshot = log_buffer.lock();
    defer snapshot.unlock();
    self.log_follow.drew(list.data().id, if (snapshot.len() > 0) snapshot.get(0).seq else 0);
    if (snapshot.len() == 0) {
        dvui.labelNoFmt(@src(), "no log lines yet", .{}, .{ .color_text = .{ .color = theme.text_ghost }, .font = ds.font(theme.font_size_md) });
        return;
    }
    for (0..snapshot.len()) |index| {
        const entry = snapshot.get(index);
        // This run's errors: the lines the status line counted.
        if (run_errors and (entry.level != .err or entry.seq < from)) continue;
        // A console error is a `warn` (it is not an engine error and must
        // not count as one), drawn in the error colour all the same.
        const console_line = std.mem.eql(u8, entry.scopeName(), console_mod.log_scope);
        const color = switch (entry.level) {
            .err => theme.destructive,
            .warn => if (console_line) theme.destructive else theme.accent,
            .info => if (console_line) theme.text_primary else theme.text_secondary,
            .debug => theme.text_muted,
        };
        var line_buf: [log_buffer.max_scope_len + log_buffer.max_line_len + 4]u8 = undefined;
        const scope = entry.scopeName();
        const line = if (scope.len == 0)
            entry.slice()
        else
            std.fmt.bufPrint(&line_buf, "({s}) {s}", .{ scope, entry.slice() }) catch entry.slice();
        dvui.labelNoFmt(line_src, line, .{}, .{
            .id_extra = @intCast(entry.seq),
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = color },
        });
    }
}

/// The number of the oldest line the log still has.
fn oldestLogLine() u64 {
    const snapshot = log_buffer.lock();
    defer snapshot.unlock();
    return if (snapshot.len() > 0) snapshot.get(0).seq else 0;
}

/// **The head of the drawer's error list** (`LogView.run_errors`, opened by a
/// click on the status line's "N errors"): how many, since what, and the way
/// back to the whole log, which the drawer always keeps.
fn drawRunErrors(self: *PreviewPane) void {
    const theme = ds.tokens.current;
    const session = self.scene.session;
    // A bar holding one row, as the perf table holds its head: a row straight
    // in the drawer would be read as a form row beside the console's input
    // line (`ui_lint` column).
    var bar = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .padding = ds.paddingXY(theme.space_md, theme.space_xs),
        .background = true,
        .color_fill = .{ .color = theme.surface_1 },
        .border = .{ .h = 1 },
        .color_border = .{ .color = theme.border_subtle },
    });
    defer bar.deinit();
    var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
    defer header.deinit();
    const errors = log_buffer.errorsSince(session.log_mark);
    const since: []const u8 = switch (session.log_mark_cause) {
        .opened => "so far",
        .play => "since Play",
        .reload => "since the scene reloaded",
    };
    var head_buffer: [64]u8 = undefined;
    const head = switch (errors) {
        0 => std.fmt.bufPrint(&head_buffer, "No errors {s}", .{since}),
        1 => std.fmt.bufPrint(&head_buffer, "1 error {s}", .{since}),
        else => std.fmt.bufPrint(&head_buffer, "{d} errors {s}", .{ errors, since }),
    } catch "errors";
    dvui.labelNoFmt(@src(), head, .{ .ellipsize = true }, .{
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = if (errors > 0) theme.destructive else theme.text_secondary },
        .gravity_y = 0.5,
        .expand = .horizontal,
    });
    if (layout.button(@src(), "all lines", .ghost).tag(log_all_tag).gravityY(0.5).draw()) self.log_view = .all;
}
