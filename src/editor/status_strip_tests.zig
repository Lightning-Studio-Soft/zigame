//! **The status strip keeps its `logs` toggle**.
//!
//! The live drive of 2026-09-24 at 1280x720 physical and 175 % found the logs
//! toggle cut to "L…"/"lo…" or pushed out of the strip entirely whenever a
//! status message was up ("Opened scene", "Moved widget", "Changed widget
//! anchor") and for the whole of Play (the perf line): the strip packed left to
//! right and the last thing drawn was the one that lost. The toggle is how a
//! person reaches the log, so it is always whole and always clickable; the
//! message and the perf line are what give way (`dry-editor/05-title-open.png`,
//! `14-editor-play.png`).
//!
//! The preview is measured at the width it really has in a 1280x720 window —
//! what is left after the chat column's own minimum — and at its minimum width,
//! at both scales.
//!
//! **And its error count is this run's**:
//! a Play and a scene reload start it again, the list it opens holds this run's
//! errors, the agent is shown the same, and the drawer keeps every line.
const std = @import("std");
const dvui = @import("dvui");
const ops = @import("../ops/ops.zig");
const preview_pane = @import("preview_pane.zig");
const shell = @import("shell.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const harness_mod = @import("pane_test_harness.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const chat_pane = @import("chat_pane.zig");
const Context = @import("context.zig").Context;

const Harness = harness_mod.Harness;
const Session = ops.Session;
const PreviewPane = preview_pane.PreviewPane;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// The longest status message the live drive saw.
const message = "Changed widget anchor";

/// The preview pane alone, filling the window, over the platformer.
const Body = struct {
    tmp: std.testing.TmpDir,
    session: *Session,
    pane: PreviewPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = Session.fixed_dt, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    fn init(harness: *Harness) !*Body {
        const self = try allocator.create(Body);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], "platformer", "Strip", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        self.* = .{
            .tmp = tmp,
            .session = session,
            .pane = PreviewPane.init(allocator, harness.device.device, harness.device.queue, harness.device.instance, &harness.overlay.renderer, session),
        };
        return self;
    }

    fn deinit(self: *Body) void {
        self.pane.deinit();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Body) void {
        self.pane.draw(&self.ctx);
        self.session.tick(Session.fixed_dt);
        self.ctx.now += Session.fixed_dt;
    }

    /// What `setNotice` does after a direct edit, for as long as it shows.
    fn showMessage(self: *Body) void {
        @memcpy(self.pane.notice[0..message.len], message);
        self.pane.notice_len = message.len;
        self.pane.notice_at = self.session.elapsed;
        self.pane.notice_run = self.session.runs;
    }
};

const State = enum { message, playing, playing_with_message };

/// The preview's width in a 1280x720 window at `scale`, in logical pixels:
/// the window, minus the chat column at the shell's default share (never under
/// its minimum), the handle and the window frame's two hairlines.
fn livePreviewWidth(scale: f32) f32 {
    const window = 1280 / scale;
    const inner = window - 2;
    const chat = shell.Shell.clampRatio(ui_dump.Scene.split_ratio, inner) * inner;
    return inner - chat - shell.Shell.handle_size;
}

fn checkStrip(scale: f32, width: f32, state: State) !void {
    const height: f32 = (720 / scale) - shell.Shell.title_bar_height - 2;
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(width * scale)), @intFromFloat(@round(height * scale)));
    defer harness.deinit();
    harness.scale = scale;
    harness.fixed_clock = true;
    // The strip says "no errors" or "N errors"; start from the empty ring so
    // an earlier test's log line is not what is being measured.
    log_buffer.clear();
    const body = try Body.init(&harness);
    defer body.deinit();
    if (state != .message) try body.session.ops().setPlayState(.playing);
    // Past a perf-line rebuild (`harness_cards.perf_interval_frames`).
    try harness.settle(body, 40);
    if (state != .playing) body.showMessage();
    try harness.settle(body, 4);
    if (state != .message) try expect(body.pane.perf_len > 0);

    var dump = try ui_dump.captureUi(allocator, &harness, body, .{ .pane = .preview, .scale = scale });
    defer dump.deinit();
    const widgets = dump.frame.widgets;
    const pane_rect = widgets[0].border;
    var logs: ?ui_lint.Widget = null;
    for (widgets) |widget| {
        if (std.mem.eql(u8, widget.tag, preview_pane.logs_toggle_tag)) logs = widget;
    }
    const toggle = logs orelse {
        std.debug.print("{s} @{d} {d}px: no logs toggle in the strip\n", .{ @tagName(state), scale, width });
        return error.NoLogsToggle;
    };
    const wanted = toggle.min_size orelse return error.NoMinSize;
    const inside = toggle.border.x >= pane_rect.x and toggle.border.x + toggle.border.w <= pane_rect.x + pane_rect.w + 0.01;
    const whole = toggle.visible and toggle.border.w + 0.5 >= wanted.w - @max(0, wanted.h - toggle.border.h);
    if (!inside or !whole) {
        std.debug.print("{s} @{d} {d}px: logs toggle at x {d:.1} w {d:.1} (wants {d:.1}) in a pane {d:.1} wide\n", .{ @tagName(state), scale, width, toggle.border.x, toggle.border.w, wanted.w, pane_rect.w });
        return error.LogsToggleCut;
    }

    // The lint agrees: nothing is cut off, outside its parent or overlapping
    // — the message and the perf line give way by ELIDING, which an expanding
    // label does inside the room it was given. The whole pane at the width a
    // 1280x720 window gives it; the strip alone at the pane's minimum, where
    // the tool bar above has its own squeeze (not this strip's business).
    var findings = try dump.lint(allocator, .{});
    defer findings.deinit();
    var counted: usize = 0;
    for (findings.items) |finding| {
        if (width == shell.Shell.preview_min_width and !inStrip(widgets, finding)) continue;
        counted += 1;
        std.debug.print("{s} @{d} {d}px: {s}:{d} {s} {s}: {s}\n", .{ @tagName(state), scale, width, finding.src_file, finding.src_line, @tagName(finding.rule), finding.widget, finding.message });
    }
    try std.testing.expectEqual(@as(usize, 0), counted);

    // …and it is a button a person can press: a click opens the log.
    try expect(!body.pane.show_logs);
    const physical = toggle.physical;
    try harness.clickAt(body, physical.x + physical.w / 2, physical.y + physical.h / 2);
    try expect(body.pane.show_logs);
}

/// Whether a finding is about a widget of the status strip: the source line of
/// one of the widgets under the strip's own box (the first widget
/// `drawStatusStrip` made).
fn inStrip(widgets: []const ui_lint.Widget, finding: ui_lint.Finding) bool {
    const root = for (widgets, 0..) |widget, index| {
        if (std.mem.eql(u8, widget.src_fn, "drawStatusStrip")) break index;
    } else return false;
    for (widgets, 0..) |widget, index| {
        if (widget.src_line != finding.src_line or !std.mem.eql(u8, widget.src_file, finding.src_file)) continue;
        var cursor: ?usize = index;
        while (cursor) |at| : (cursor = widgets[at].parent) {
            if (at == root) return true;
        }
    }
    return false;
}

test "the logs toggle stays whole and clickable beside a status message and during Play at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        for ([_]f32{ livePreviewWidth(scale), shell.Shell.preview_min_width }) |width| {
            for ([_]State{ .message, .playing, .playing_with_message }) |state| {
                try checkStrip(scale, width, state);
            }
        }
    }
}

/// The status line's text (the one label of `drawStatusStrip` that says how
/// many errors there are), from a dump of the preview.
fn statusText(dump: *const ui_dump.Dump) ?[]const u8 {
    for (dump.frame.widgets) |widget| {
        if (!std.mem.eql(u8, widget.src_fn, "drawStatusStrip")) continue;
        if (std.mem.indexOf(u8, widget.text, "error") != null) return widget.text;
    }
    return null;
}

/// How many widgets of the log drawer show `needle`.
fn drawerLines(dump: *const ui_dump.Dump, needle: []const u8) usize {
    var found: usize = 0;
    for (dump.frame.widgets) |widget| {
        if (!std.mem.eql(u8, widget.src_fn, "drawLogDrawer") and !std.mem.eql(u8, widget.src_fn, "drawRunErrors")) continue;
        if (std.mem.indexOf(u8, widget.text, needle) != null) found += 1;
    }
    return found;
}

fn expectStatus(harness: *Harness, body: *Body, wanted: []const u8) !void {
    try harness.settle(body, 3);
    var dump = try ui_dump.captureUi(allocator, harness, body, .{ .pane = .preview, .scale = harness.scale });
    defer dump.deinit();
    const text = statusText(&dump) orelse return error.NoStatusLine;
    // The word whole: "1 error" is not "1 errors".
    const at = std.mem.indexOf(u8, text, wanted);
    const whole = if (at) |start| start + wanted.len == text.len or text[start + wanted.len] != 's' else false;
    if (!whole) {
        std.debug.print("the status line says \"{s}\", wanted \"{s}\" in it\n", .{ text, wanted });
        return error.WrongErrorCount;
    }
}

/// The widget carrying `tag` in a dump, or null.
fn tagged(dump: *const ui_dump.Dump, tag: []const u8) ?ui_lint.Widget {
    for (dump.frame.widgets) |widget| {
        if (std.mem.eql(u8, widget.tag, tag)) return widget;
    }
    return null;
}

fn clickTag(harness: *Harness, body: *Body, tag: []const u8) !void {
    try harness.settle(body, 2);
    var dump = try ui_dump.captureUi(allocator, harness, body, .{ .pane = .preview, .scale = harness.scale });
    defer dump.deinit();
    const widget = tagged(&dump, tag) orelse {
        std.debug.print("no widget tagged {s}\n", .{tag});
        return error.NoSuchWidget;
    };
    const physical = widget.physical;
    try harness.clickAt(body, physical.x + physical.w / 2, physical.y + physical.h / 2);
}

fn checkErrorCount(scale: f32) !void {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(1100 * scale)), @intFromFloat(@round(640 * scale)));
    defer harness.deinit();
    harness.scale = scale;
    harness.fixed_clock = true;
    log_buffer.clear();
    const body = try Body.init(&harness);
    defer body.deinit();

    // Two errors while editing: counted.
    log_buffer.push(.err, "strip test: edit mode broke");
    log_buffer.push(.err, "strip test: edit mode broke again");
    try expectStatus(&harness, body, "2 errors");

    // Play starts the count again; the run's own error counts, in the singular.
    try body.session.ops().setPlayState(.playing);
    try expectStatus(&harness, body, "no errors");
    log_buffer.push(.err, "strip test: the run broke");
    try expectStatus(&harness, body, "1 error");
    // Stop is not a new run: what it broke is still on the line.
    try body.session.ops().setPlayState(.stopped);
    try expectStatus(&harness, body, "1 error");

    // A scene reload starts it again too.
    try body.session.reloadScene();
    try expectStatus(&harness, body, "no errors");

    // The whole log stays in the drawer (the `logs` toggle): all three lines.
    try clickTag(&harness, body, preview_pane.logs_toggle_tag);
    try expect(body.pane.show_logs);
    {
        try harness.settle(body, 2);
        var dump = try ui_dump.captureUi(allocator, &harness, body, .{ .pane = .preview, .scale = scale });
        defer dump.deinit();
        try std.testing.expectEqual(@as(usize, 3), drawerLines(&dump, "strip test:"));
    }
    try clickTag(&harness, body, preview_pane.logs_toggle_tag);
    try expect(!body.pane.show_logs);

    // The list the count opens is this run's errors: one, under a head that
    // says since what, with the way back to every line.
    log_buffer.push(.err, "strip test: the reloaded scene broke");
    try expectStatus(&harness, body, "1 error");
    try clickTag(&harness, body, preview_pane.errors_tag);
    try expect(body.pane.show_logs);
    {
        try harness.settle(body, 2);
        var dump = try ui_dump.captureUi(allocator, &harness, body, .{ .pane = .preview, .scale = scale });
        defer dump.deinit();
        try std.testing.expectEqual(@as(usize, 1), drawerLines(&dump, "strip test:"));
        try std.testing.expectEqual(@as(usize, 1), drawerLines(&dump, "1 error since the scene reloaded"));
        var findings = try dump.lint(allocator, .{});
        defer findings.deinit();
        for (findings.items) |finding| {
            std.debug.print("error list @{d}: {s}:{d} {s} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.widget, finding.message });
        }
        try std.testing.expectEqual(@as(usize, 0), findings.items.len);
    }
    try clickTag(&harness, body, preview_pane.log_all_tag);
    {
        try harness.settle(body, 2);
        var dump = try ui_dump.captureUi(allocator, &harness, body, .{ .pane = .preview, .scale = scale });
        defer dump.deinit();
        try std.testing.expectEqual(@as(usize, 4), drawerLines(&dump, "strip test:"));
    }
}

test "the error count and the list it opens start fresh with each Play and each scene reload; the log drawer keeps every line" {
    for ([_]f32{ 1, 1.75 }) |scale| try checkErrorCount(scale);
}

test "the agent's context lists this run's errors, not the ones before the last Play" {
    var harness = try harness_mod.openShared(allocator, 1100, 640);
    defer harness.deinit();
    log_buffer.clear();
    const body = try Body.init(&harness);
    defer body.deinit();
    var chat = try chat_pane.ChatPane.initDemo(allocator, body.session);
    defer chat.deinit();

    log_buffer.push(.err, "strip test: left from editing");
    {
        const message_text = try chat.withContext("why?");
        defer allocator.free(message_text);
        try expect(std.mem.indexOf(u8, message_text, "left from editing") != null);
    }
    try body.session.ops().setPlayState(.playing);
    {
        const message_text = try chat.withContext("why?");
        defer allocator.free(message_text);
        try expect(std.mem.indexOf(u8, message_text, "recent engine errors") == null);
    }
    log_buffer.push(.err, "strip test: this run broke");
    const message_text = try chat.withContext("why?");
    defer allocator.free(message_text);
    try expect(std.mem.indexOf(u8, message_text, "this run broke") != null);
    try expect(std.mem.indexOf(u8, message_text, "left from editing") == null);
}

/// Whether the log drawer shows the line that says exactly `text`, inside the
/// drawer's visible rect (a line scrolled out of view is laid out but clipped).
fn logLineShown(dump: *const ui_dump.Dump, text: []const u8) bool {
    var drawer: ?ui_lint.Rect = null;
    for (dump.frame.widgets) |widget| {
        if (std.mem.eql(u8, widget.src_fn, "drawLogDrawer") and widget.depth == 1) drawer = widget.border;
    }
    const area = drawer orelse return false;
    for (dump.frame.widgets) |widget| {
        if (!std.mem.eql(u8, widget.text, text)) continue;
        const r = widget.border;
        return widget.visible and r.y >= area.y - 0.5 and r.y + r.h <= area.y + area.h + 0.5;
    }
    return false;
}

fn pushLines(from: usize, to: usize) void {
    var buffer: [32]u8 = undefined;
    for (from..to) |index| log_buffer.push(.info, std.fmt.bufPrint(&buffer, "follow line {d:0>3}", .{index}) catch unreachable);
}

fn expectLogLine(harness: *Harness, body: *Body, text: []const u8, shown: bool) !void {
    try harness.settle(body, 3);
    var dump = try ui_dump.captureUi(allocator, harness, body, .{ .pane = .preview, .scale = harness.scale });
    defer dump.deinit();
    if (logLineShown(&dump, text) != shown) {
        std.debug.print("log line \"{s}\": wanted {s}\n", .{ text, if (shown) "on screen" else "scrolled out of view" });
        return error.LogLineWrongPlace;
    }
}

test "the log drawer stays where the person scrolled while new lines arrive, and Jump to latest follows again" {
    const scale: f32 = 1.75;
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(1100 * scale)), @intFromFloat(@round(640 * scale)));
    defer harness.deinit();
    harness.scale = scale;
    harness.fixed_clock = true;
    log_buffer.clear();
    const body = try Body.init(&harness);
    defer body.deinit();
    pushLines(0, 120);
    body.pane.show_logs = true;
    // Following: the newest line is on screen.
    try expectLogLine(&harness, body, "follow line 119", true);

    // The wheel, over the list, a long way up.
    try harness.open();
    // Just under the strip is the top of the list (`drawLogDrawer`).
    const toggle = dvui.tagGet(preview_pane.logs_toggle_tag) orelse return error.NoLogsToggle;
    try harness.moveTo(toggle.rect.x - 200, toggle.rect.y + toggle.rect.h + 60);
    try harness.wheel(40);
    body.draw();
    try harness.close();
    try harness.settle(body, 3);
    try expectLogLine(&harness, body, "follow line 119", false);

    // New lines arrive: the drawer stays where the person put it.
    pushLines(120, 140);
    try expectLogLine(&harness, body, "follow line 139", false);
    try expectLogLine(&harness, body, "follow line 119", false);

    // "Jump to latest" brings the end back, and the list follows it again.
    try clickTag(&harness, body, preview_pane.log_latest_tag);
    try expectLogLine(&harness, body, "follow line 139", true);
    pushLines(140, 150);
    try expectLogLine(&harness, body, "follow line 149", true);
}

/// Where the log line that says exactly `text` is, and the bar of the list it
/// is in: physical px down the screen.
const LogPlace = struct { line: f32, bar_x: f32, track: f32, track_height: f32, thumb: f32 };

fn logPlace(harness: *Harness, body: *Body, text: []const u8) !LogPlace {
    var dump = try ui_dump.captureUi(allocator, harness, body, .{ .pane = .preview, .scale = harness.scale });
    defer dump.deinit();
    const widgets = dump.frame.widgets;
    var line: ?f32 = null;
    var list: ui_lint.Rect = .{};
    var above: ?usize = null;
    for (widgets) |widget| {
        if (std.mem.eql(u8, widget.text, text)) line = widget.physical.y;
        if (!std.mem.eql(u8, widget.tag, preview_pane.log_list_tag)) continue;
        list = widget.physical;
        above = widget.parent;
    }
    // The box its lines go past in: the nearest scroll container above them.
    while (above) |index| : (above = widgets[index].parent) {
        if (std.mem.startsWith(u8, widgets[index].name, "ScrollContainer")) break;
    }
    const view = widgets[above orelse return error.NoLogList].physical;
    const height = @max(20 * harness.scale, view.h * view.h / list.h);
    return .{
        .line = line orelse return error.NoSuchLogLine,
        .bar_x = view.x + view.w - 5 * harness.scale,
        .track = view.y,
        .track_height = view.h,
        .thumb = view.y + (view.h - height) * (view.y - list.y) / @max(list.h - view.h, 1) + height / 2,
    };
}

/// One frame with the pointer at `(x, y)`, `press`ed or `release`d in it.
fn hand(harness: *Harness, body: *Body, x: f32, y: f32, what: enum { move, press, release }) !void {
    try harness.open();
    try harness.moveTo(x, y);
    switch (what) {
        .move => {},
        .press => try harness.press(),
        .release => try harness.release(),
    }
    body.draw();
    try harness.close();
    try harness.frame(body);
}

test "the log drawer holds still under a reader and under a hand on its thumb, while old lines leave and new ones arrive" {
    for ([_]f32{ 1, 1.25, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(1100 * scale)), @intFromFloat(@round(640 * scale)));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        harness.drawn = false;
        log_buffer.clear();
        const body = try Body.init(&harness);
        defer body.deinit();
        // As many lines as the log keeps: each new one takes the oldest away.
        pushLines(0, log_buffer.capacity);
        body.pane.show_logs = true;
        try harness.settle(body, 6);

        // The thumb dragged up the track, and held there by a hand that
        // trembles by a pixel.
        const start = try logPlace(&harness, body, "follow line 199");
        const x = start.bar_x;
        try hand(&harness, body, x, start.thumb, .press);
        const goal = start.track + start.track_height * 0.6;
        for (1..9) |step| try hand(&harness, body, x, start.thumb + (goal - start.thumb) * @as(f32, @floatFromInt(step)) / 8, .move);
        const held = try logPlace(&harness, body, "follow line 110");
        try std.testing.expect(!body.pane.log_follow.following);
        for (0..31) |index| {
            pushLines(200 + index, 201 + index);
            try hand(&harness, body, x, goal + @as(f32, @floatFromInt(index % 2)), .move);
        }
        const after_hand = try logPlace(&harness, body, "follow line 110");
        // Let go, and read on: still the same place.
        try hand(&harness, body, x, goal, .release);
        const reading = try logPlace(&harness, body, "follow line 110");
        pushLines(231, 251);
        try harness.settle(body, 3);
        const after_lines = try logPlace(&harness, body, "follow line 110");
        // The hand is back on the pixel it held.
        const trembled = @abs(after_hand.line - held.line);
        const slid = @abs(after_lines.line - reading.line);
        if (trembled < 1.5 and slid < 1.5) continue;
        std.debug.print("@{d}: line 110 moved by {d:.1} px under the hand, and by {d:.1} px while it was read\n", .{ scale, trembled, slid });
        return error.LogMoved;
    }
}

/// The status strip's frame-rate text this frame: the label that says "fps".
fn fpsText(harness: *Harness, body: *Body, out: []u8) ![]const u8 {
    var dump = try ui_dump.captureUi(allocator, harness, body, .{ .pane = .preview, .scale = harness.scale });
    defer dump.deinit();
    for (dump.frame.widgets) |widget| {
        if (std.mem.indexOf(u8, widget.text, " fps") == null) continue;
        const end = std.mem.indexOf(u8, widget.text, " ms") orelse return error.NoFrameTime;
        const text = widget.text[0 .. end + 3];
        @memcpy(out[0..text.len], text);
        return out[0..text.len];
    }
    return error.NoFpsText;
}

test "the strip's fps and ms are the mean of the last second, rewritten at most twice a second" {
    const scale: f32 = 1.75;
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(1100 * scale)), @intFromFloat(@round(640 * scale)));
    defer harness.deinit();
    harness.scale = scale;
    harness.fixed_clock = true;
    log_buffer.clear();
    const body = try Body.init(&harness);
    defer body.deinit();
    try harness.settle(body, 2);

    // A jittery host: 8 ms and 32 ms frames, alternating, for 1.6 seconds:
    // 125 and 31 fps by the frame, 50 on average.
    var last: [64]u8 = undefined;
    var last_len: usize = 0;
    var changes: usize = 0;
    var elapsed: f32 = 0;
    var index: usize = 0;
    while (elapsed < 1.6) : (index += 1) {
        const dt: f32 = if (index % 2 == 0) 0.008 else 0.032;
        body.ctx.dt = dt;
        body.ctx.fps = 1 / dt;
        body.ctx.frame_ms = dt * 1000;
        elapsed += dt;
        var buffer: [64]u8 = undefined;
        const shown = try fpsText(&harness, body, &buffer);
        if (index > 0 and !std.mem.eql(u8, shown, last[0..last_len])) changes += 1;
        @memcpy(last[0..shown.len], shown);
        last_len = shown.len;
    }
    if (changes > 4) {
        std.debug.print("the fps text changed {d} times in 1.6 s; the last was \"{s}\"\n", .{ changes, last[0..last_len] });
        return error.FpsTextFlickers;
    }
    // …and what it settles on is the window's mean, not one frame's.
    try expect(std.mem.indexOf(u8, last[0..last_len], "50 fps") != null);
    try expect(std.mem.indexOf(u8, last[0..last_len], "20.0 ms") != null);
}

/// Where the words after the readout start this frame, in physical pixels.
fn wordsLeft(harness: *Harness, body: *Body) !f32 {
    var dump = try ui_dump.captureUi(allocator, harness, body, .{ .pane = .preview, .scale = harness.scale });
    defer dump.deinit();
    for (dump.frame.widgets) |widget| {
        if (std.mem.startsWith(u8, widget.text, "· ") and std.mem.indexOf(u8, widget.text, " entities") != null) return widget.physical.x;
    }
    return error.NoWordsAfterTheReadout;
}

test "the words after the strip's fps and ms stay put whatever the numbers are" {
    const scale: f32 = 1.75;
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(1100 * scale)), @intFromFloat(@round(640 * scale)));
    defer harness.deinit();
    harness.scale = scale;
    harness.fixed_clock = true;
    log_buffer.clear();
    const body = try Body.init(&harness);
    defer body.deinit();
    try harness.settle(body, 2);

    var first: ?f32 = null;
    // Every digit in every place, one to three places of fps and both of ms:
    // in a proportional face no digit may be wider than the room kept for it.
    for ([_][2]f32{
        .{ 60, 16.7 },  .{ 8, 8.8 },    .{ 111, 11.1 }, .{ 222, 22.2 }, .{ 333, 33.3 }, .{ 444, 44.4 },
        .{ 555, 55.5 }, .{ 666, 66.6 }, .{ 777, 77.7 }, .{ 888, 88.8 }, .{ 999, 99.9 },
    }) |numbers| {
        body.pane.frame_readout = .{ .fps = numbers[0], .ms = numbers[1] };
        const left = try wordsLeft(&harness, body);
        if (first) |expected| {
            if (@abs(left - expected) > 0.01) {
                std.debug.print("at {d} fps the words start at {d:.2}, not {d:.2}\n", .{ numbers[0], left, expected });
                return error.StripShifts;
            }
        } else first = left;
    }
}
