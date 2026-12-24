//! **A newer zigame, through the real chat pane** (`update_notice.zig`;
//! docs/EDITOR.md → "A newer zigame"). GitHub is a fake and the browser a
//! recorder; the state is the test's own, never the person's `editor.json`.
//!
//! - the question shows on the first launch only, after the trust card, and
//!   is marked asked the moment it shows (an ignored card never comes back);
//! - its two buttons keep the answer, and Tab reaches them;
//! - the line shows for a newer version not dismissed; Download opens the
//!   release page, Dismiss hides that version only;
//! - the daily check runs once a run and only when on; Check for updates asks
//!   now whatever the setting and says what it found; Release notes opens the
//!   latest release's page;
//! - the card, the line and the Settings rows lint clean at 1.0 and 1.75.
const std = @import("std");
const dvui = @import("dvui");
const ops = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const trust_card = @import("trust_card.zig");
const update_notice = @import("update_notice.zig");
const settings_rows = @import("settings_rows.zig");
const engine_release = @import("../package/engine_release.zig");
const release_tests = @import("../package/engine_release_tests.zig");
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const Patience = @import("../harness/patience.zig").Patience;

const ChatPane = chat_pane.ChatPane;
const Harness = harness_mod.Harness;
const FakeGitHub = release_tests.FakeGitHub;
const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

/// Newer than any zigame this test will meet.
const far_version = "999.0.0";
const far_page = engine_release.page_prefix ++ "tag/v" ++ far_version;

const Fixture = struct {
    tmp: testing.TmpDir,
    session: *ops.Session,
    pane: ChatPane,
    state: engine_release.State,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    /// A demo chat over an empty project; the state is handed over in `draw`,
    /// the way the shell does every frame.
    fn init(fixture: *Fixture, state: engine_release.State) !void {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        var project = try ops.Project.createWithOptions(allocator, buffer[0..length], "empty", "update notice", .{ .git = false });
        project.deinit();
        const session = try ops.Session.open(allocator, io, buffer[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        fixture.* = .{ .tmp = tmp, .session = session, .pane = try ChatPane.initDemo(allocator, session), .state = state };
        // An empty chat, as a first launch shows it: the demo's scripted
        // conversation would scroll the card out of view. Nothing streams
        // (no `update` runs here), so no index into it is left behind.
        fixture.pane.convo.clear();
        fixture.pane.mode.demo = .{ .screenshot_pixels = fixture.pane.mode.demo.screenshot_pixels };
    }

    fn deinit(self: *Fixture) void {
        self.pane.deinit();
        self.session.deinit();
        self.tmp.cleanup();
    }

    pub fn draw(self: *Fixture) void {
        self.pane.update_check = &self.state;
        self.pane.draw(&self.ctx);
    }

    /// Put a trust card up, as `ProjectRuntime.start` does for a folder
    /// never trusted here (the list is a file of the test's own).
    fn raiseTrustCard(self: *Fixture) !void {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(io, &buffer);
        const store = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", "trusted.json" });
        defer allocator.free(store);
        self.pane.trust_prompt = try trust_card.Prompt.forProject(allocator, io, self.session.project.root, store);
        try expect(self.pane.trust_prompt != null);
    }

    fn click(self: *Fixture, harness: *Harness, tag: []const u8) !void {
        try clickIn(self, harness, tag);
    }

    fn lastNote(self: *Fixture) []const u8 {
        var index = self.pane.convo.entries.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.pane.convo.entries.items[index]) {
                .system => |note| return note.text,
                else => {},
            }
        }
        return "";
    }
};

/// Settings → Updates alone, on a sheet-wide column.
const SettingsRows = struct {
    state: engine_release.State,
    changed: usize = 0,

    pub fn draw(self: *SettingsRows) void {
        var column = dvui.box(@src(), .{ .dir = .vertical, .gap = 8 }, .{ .expand = .both, .padding = dvui.Rect.all(16) });
        defer column.deinit();
        settings_rows.beginPage(column.data().contentRect().w, false);
        if (update_notice.drawSettings(&self.state)) self.changed += 1;
    }
};

fn clickIn(body: anytype, harness: *Harness, tag: []const u8) !void {
    try harness.settle(body, 5);
    try harness.open();
    errdefer harness.close() catch {};
    harness.moveToTag(tag) catch |err| {
        std.debug.print("@{d}: cannot reach \"{s}\" ({s})\n", .{ harness.scale, tag, @errorName(err) });
        return err;
    };
    try harness.press();
    try harness.release();
    body.draw();
    try harness.close();
    try harness.settle(body, 2);
}

fn shown(harness: *Harness, tag: []const u8) bool {
    const found = harness.window().tags.get(tag) orelse return false;
    return found.visible;
}

fn focusedWidget(harness: *Harness) ?u64 {
    const panel = harness.window().subwindows.focused() orelse return null;
    const id = panel.focused_widget_id orelse return null;
    return id.asU64();
}

/// A fresh checker answering from `github`, with `links` for a browser.
fn resetChecker(github: ?*FakeGitHub, links: ?*update_notice.LinkRecorder, now: i64) void {
    update_notice.shared = .{ .fetcher = if (github) |fake| fake.fetcher() else null, .links = links, .now = now };
}

/// Wait for the worker (it answers from a fake, as soon as its thread runs)
/// and keep what it found.
fn finish(state: *engine_release.State) !void {
    var patience: Patience = .start(io, "the update check's worker");
    while (update_notice.shared.running()) {
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try expect(update_notice.shared.poll(state, io));
}

const start: i64 = 1_800_000_000;

test "the version question shows on one launch only, and is marked asked the moment it shows" {
    defer update_notice.shared = .{};
    resetChecker(null, null, start);
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var first: Fixture = undefined;
    try first.init(.{});
    defer first.deinit();
    try harness.settle(&first, 4);
    try expect(shown(&harness, update_notice.question_tag));
    // Asked already, and off: a launch where it is closed or ignored leaves
    // the daily check off and never asks again.
    try expectEqual(engine_release.Choice.off, first.state.choice);
    try expect(first.pane.update_question);

    var second: Fixture = undefined;
    try second.init(first.state);
    defer second.deinit();
    try harness.settle(&second, 4);
    try expect(!shown(&harness, update_notice.question_tag));
    try expect(!second.pane.update_question);
    try expectEqual(engine_release.Choice.off, second.state.choice);
}

test "nobody is asked about versions at their first launch: the next one asks, and an answer given before still counts" {
    var asked_yet: engine_release.State = .{};
    try expectEqual(null, update_notice.forChat(&asked_yet, true));
    try expectEqual(&asked_yet, update_notice.forChat(&asked_yet, false).?);
    var daily: engine_release.State = .{ .choice = .on };
    try expectEqual(&daily, update_notice.forChat(&daily, true).?);
}

test "the version question waits for the trust card and is never shown over or before it" {
    defer update_notice.shared = .{};
    resetChecker(null, null, start);
    var harness = try harness_mod.openShared(allocator, 560, 900);
    defer harness.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.raiseTrustCard();
    try harness.settle(&fixture, 4);
    try expect(shown(&harness, trust_card.card_tag));
    try expect(!shown(&harness, update_notice.question_tag));
    try expectEqual(engine_release.Choice.not_asked, fixture.state.choice);
    // The trust card answered: now the question.
    try fixture.click(&harness, trust_card.decline_tag);
    try expect(fixture.pane.trust_prompt == null);
    try harness.settle(&fixture, 3);
    try expect(shown(&harness, update_notice.question_tag));
    try expectEqual(engine_release.Choice.off, fixture.state.choice);
}

test "Check once a day turns the daily check on; No thanks keeps it off; both say so" {
    defer update_notice.shared = .{};
    resetChecker(null, null, start);
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    {
        var fixture: Fixture = undefined;
        try fixture.init(.{});
        defer fixture.deinit();
        try fixture.click(&harness, update_notice.question_yes_tag);
        try expectEqual(engine_release.Choice.on, fixture.state.choice);
        try expect(!fixture.pane.update_question);
        try expect(!shown(&harness, update_notice.question_tag));
        try expectEqualStrings(update_notice.yes_note, fixture.lastNote());
    }
    {
        var fixture: Fixture = undefined;
        try fixture.init(.{});
        defer fixture.deinit();
        try fixture.click(&harness, update_notice.question_no_tag);
        try expectEqual(engine_release.Choice.off, fixture.state.choice);
        try expect(!shown(&harness, update_notice.question_tag));
        try expectEqualStrings(update_notice.no_note, fixture.lastNote());
    }
}

test "the version question is a keyboard stop: Tab reaches Check once a day and Enter answers it" {
    defer update_notice.shared = .{};
    resetChecker(null, null, start);
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try harness.settle(&fixture, 5);
    const yes = harness.window().tags.get(update_notice.question_yes_tag) orelse return error.TagNotFound;
    var steps: usize = 0;
    while (focusedWidget(&harness) != yes.id.asU64()) : (steps += 1) {
        if (steps > 80) return error.QuestionNeverReached;
        try harness.open();
        try harness.pressKey(.tab);
        fixture.draw();
        try harness.close();
    }
    try harness.open();
    try harness.pressKey(.enter);
    fixture.draw();
    try harness.close();
    try harness.settle(&fixture, 2);
    try expectEqual(engine_release.Choice.on, fixture.state.choice);
}

test "the line shows a newer version; Download opens its release page and Dismiss hides that version only" {
    defer update_notice.shared = .{};
    var links: update_notice.LinkRecorder = .{};
    resetChecker(null, &links, start);
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(.{ .choice = .on, .checked_at = start, .newest = .of(far_version), .page = .of(far_page) });
    defer fixture.deinit();
    try harness.settle(&fixture, 4);
    try expect(shown(&harness, update_notice.line_tag));
    try expect(!shown(&harness, update_notice.question_tag));

    try fixture.click(&harness, update_notice.download_tag);
    try expectEqual(@as(usize, 1), links.count);
    try expectEqualStrings(far_page, links.opened());
    // Nothing installs, nothing else is kept.
    try expectEqualStrings(far_version, fixture.state.newest.slice());

    try fixture.click(&harness, update_notice.dismiss_tag);
    try expect(!shown(&harness, update_notice.line_tag));
    try expectEqualStrings(far_version, fixture.state.dismissed.slice());
    // A version after the dismissed one brings the line back.
    fixture.state.newest = .of("999.0.1");
    try harness.settle(&fixture, 3);
    try expect(shown(&harness, update_notice.line_tag));
    // The daily check turned off takes it away.
    fixture.state.choice = .off;
    try harness.settle(&fixture, 3);
    try expect(!shown(&harness, update_notice.line_tag));
}

test "the daily check runs once a run, only when on and a day has passed, off the frame" {
    defer update_notice.shared = .{};
    var body_buffer: [512]u8 = undefined;
    var github: FakeGitHub = .{ .body = release_tests.releaseBody(&body_buffer, far_version) };
    resetChecker(&github, null, start);
    var state: engine_release.State = .{};
    // Never asked, or off: nothing is fetched.
    try expect(!update_notice.shared.startDaily(&state, io));
    state.choice = .off;
    try expect(!update_notice.shared.startDaily(&state, io));
    try expectEqual(@as(usize, 0), github.calls);
    // On: one check, kept on the UI thread's poll.
    state.choice = .on;
    try expect(update_notice.shared.startDaily(&state, io));
    try finish(&state);
    try expectEqual(@as(usize, 1), github.calls);
    try expectEqualStrings(far_version, state.newest.slice());
    try expectEqual(start, state.checked_at);
    // Once a run, even with the clock a day on.
    update_notice.shared.now = start + engine_release.interval_seconds;
    try expect(!update_notice.shared.startDaily(&state, io));
    try expectEqual(@as(usize, 1), github.calls);
    // The next run, the same day: not due.
    resetChecker(&github, null, start + 60);
    try expect(!update_notice.shared.startDaily(&state, io));
    try expectEqual(@as(usize, 1), github.calls);
    // Offline is silent and changes nothing.
    github.offline = true;
    resetChecker(&github, null, start + engine_release.interval_seconds);
    try expect(update_notice.shared.startDaily(&state, io));
    try finish(&state);
    try expectEqual(@as(usize, 2), github.calls);
    try expectEqual(start, state.checked_at);
    try expect(update_notice.shared.shown == null);
}

test "Check for updates asks now whatever the setting and says what it found; Release notes opens the latest page" {
    defer update_notice.shared = .{};
    var body_buffer: [512]u8 = undefined;
    var github: FakeGitHub = .{ .body = release_tests.releaseBody(&body_buffer, far_version) };
    var links: update_notice.LinkRecorder = .{};
    resetChecker(&github, &links, start);
    var harness = try harness_mod.openShared(allocator, 640, 480);
    defer harness.deinit();
    var rows: SettingsRows = .{ .state = .{ .choice = .off } };
    try clickIn(&rows, &harness, update_notice.check_now_tag);
    try finish(&rows.state);
    try harness.settle(&rows, 3);
    try expectEqual(@as(usize, 1), github.calls);
    // Kept, but the setting stays off and so does the chat's line.
    try expectEqual(engine_release.Choice.off, rows.state.choice);
    try expect(engine_release.bannerVersion(&rows.state, "1.0.0") == null);
    try expect(shown(&harness, update_notice.result_tag));
    try expect(shown(&harness, update_notice.result_download_tag));
    try clickIn(&rows, &harness, update_notice.result_download_tag);
    try expectEqualStrings(far_page, links.opened());

    try clickIn(&rows, &harness, update_notice.notes_tag);
    try expectEqualStrings(engine_release.latest_page, links.opened());
    try expectEqual(@as(usize, 1), github.calls);

    // Offline: "Couldn't reach GitHub", and no Download.
    github.offline = true;
    try clickIn(&rows, &harness, update_notice.check_now_tag);
    try finish(&rows.state);
    try harness.settle(&rows, 3);
    try expectEqual(@as(usize, 2), github.calls);
    try expect(update_notice.shared.shown.? == .offline);
    try expect(shown(&harness, update_notice.result_tag));
    try expect(!shown(&harness, update_notice.result_download_tag));

    // The switch is the person's: on, then off again.
    try expectEqual(@as(usize, 0), rows.changed);
    try clickIn(&rows, &harness, update_notice.daily_tag);
    try expectEqual(engine_release.Choice.on, rows.state.choice);
    try clickIn(&rows, &harness, update_notice.daily_tag);
    try expectEqual(engine_release.Choice.off, rows.state.choice);
    try expectEqual(@as(usize, 2), rows.changed);
}

test "only zigame's own release pages open" {
    defer update_notice.shared = .{};
    var links: update_notice.LinkRecorder = .{};
    resetChecker(null, &links, start);
    try expect(!update_notice.openPage("https://example.com/releases/tag/v9.0.0"));
    try expect(!update_notice.openPage(engine_release.page_prefix ++ "../../evil"));
    try expectEqual(@as(usize, 0), links.count);
    try expect(update_notice.openPage(far_page));
    try expect(update_notice.openPage(engine_release.latest_page));
    try expectEqual(@as(usize, 2), links.count);
}

test "the version question, the line and the Settings rows lint clean at 1.0 and 1.75" {
    defer update_notice.shared = .{};
    var body_buffer: [512]u8 = undefined;
    var github: FakeGitHub = .{ .body = release_tests.releaseBody(&body_buffer, far_version) };
    var links: update_notice.LinkRecorder = .{};
    for ([_]f32{ 1, 1.75 }) |scale| {
        resetChecker(&github, &links, start);
        var harness = try harness_mod.openShared(allocator, @intFromFloat(520 * scale), @intFromFloat(720 * scale));
        defer harness.deinit();
        harness.drawn = true;
        harness.scale = scale;
        var question: Fixture = undefined;
        try question.init(.{});
        defer question.deinit();
        var line: Fixture = undefined;
        try line.init(.{ .choice = .on, .checked_at = start, .newest = .of(far_version), .page = .of(far_page) });
        defer line.deinit();
        var rows: SettingsRows = .{ .state = .{ .choice = .on } };
        try expect(update_notice.shared.checkNow(.stable));
        try finish(&rows.state);
        inline for (.{ "question", "line", "settings" }) |name| {
            const body = if (comptime std.mem.eql(u8, name, "question")) &question else if (comptime std.mem.eql(u8, name, "line")) &line else &rows;
            try harness.settle(body, 4);
            var lint = try harness.lintUi(body, allocator);
            defer lint.findings.deinit();
            defer lint.dump.deinit();
            for (lint.findings.items) |finding| {
                std.debug.print("update {s} @{d}: {s}:{d} {s}: {s} ({s} in {s})\n", .{ name, scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message, finding.widget, finding.parent });
            }
            try expectEqual(@as(usize, 0), lint.findings.items.len);
            // The picture, for a person reviewing the look (not a golden): the
            // lint is the measurement, this is what it measured.
            const pixels = try harness.readback(allocator);
            defer allocator.free(pixels);
            var path_buffer: [96]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/ui-review/update-{s}@{d}.png", .{ name, scale });
            try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, path);
        }
    }
}

// ─── zigame updating itself ──────────────────────────────────────────────────

const update_engine = @import("../package/update_engine.zig");
const update_swap = @import("../package/update_engine_swap.zig");
const update_run = @import("../package/update_engine_run.zig");
const update_testing = @import("../package/update_engine_testing.zig");
const manifest_sign = @import("../package/manifest_sign.zig");

/// A downloaded zigame 1.1.0 in a temp folder, the editor's edge over it, a
/// fake GitHub serving 1.2.0 signed by a test key, and a window that counts
/// closes. `install()` hands the installer to the editor's code.
const SelfUpdate = struct {
    sandbox: update_testing.Sandbox,
    edge: update_run.Edge,
    net: update_testing.FakeNet = .{},
    public: manifest_sign.PublicText = undefined,
    closes: usize = 0,

    fn init(world: *SelfUpdate) !void {
        world.* = .{ .sandbox = try update_testing.Sandbox.init(), .edge = undefined, .public = try update_testing.testPublic(7) };
        errdefer world.sandbox.deinit();
        const found: update_engine.Found = .{ .install = try update_testing.installed(&world.sandbox, .windows_folder, "1.1.0") };
        world.edge = .{ .allocator = allocator, .io = io, .found = found, .current_version = "1.1.0", .public_key = &world.public };
        try update_testing.serveRelease(&world.net, &world.sandbox, .windows_folder, "1.2.0", .{});
        update_run.restart.clear();
        update_notice.installer = .{
            .edge = &world.edge,
            .fetcher = world.net.fetcher(),
            .public_key = &world.public,
            .manifest_url = update_testing.list_url,
            .current_version = "1.1.0",
            .closes = &world.closes,
        };
    }

    fn deinit(world: *SelfUpdate) void {
        update_notice.installer = .{};
        update_run.restart.clear();
        world.edge.deinit();
        world.net.deinit();
        world.sandbox.deinit();
    }

    fn live(world: *SelfUpdate) ![]u8 {
        const found = world.edge.install().?;
        return update_testing.labelOf(found, found.parent);
    }

    fn has(world: *SelfUpdate, name: []const u8) bool {
        const path = world.edge.install().?.workPath(allocator, name) catch return false;
        defer allocator.free(path);
        return update_testing.exists(path);
    }
};

/// Wait for the installer's download (a fake answers as soon as its thread
/// runs) and keep it.
fn finishDownload(state: *engine_release.State) !void {
    var patience: Patience = .start(io, "the installer's download");
    while (update_notice.installer.downloading()) {
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    update_notice.installer.poll(state);
}

test "Update and restart on the line downloads and checks the update, closes the editor, and the close puts it in place" {
    defer update_notice.shared = .{};
    resetChecker(null, null, start);
    var world: SelfUpdate = undefined;
    try world.init();
    defer world.deinit();
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(.{ .choice = .on, .checked_at = start, .newest = .of(far_version), .page = .of(far_page) });
    defer fixture.deinit();
    try harness.settle(&fixture, 4);
    try expect(shown(&harness, update_notice.update_restart_tag));
    // Nothing was fetched before the click.
    try expectEqual(@as(usize, 0), world.net.asked.items.len);

    try fixture.click(&harness, update_notice.update_restart_tag);
    try finishDownload(&fixture.state);
    try expectEqual(@as(usize, 1), world.closes);
    try expect(update_run.restart.isRequested());
    try expect(world.has(update_engine.pending_name));
    // The editor closed: its edge puts 1.2.0 in place (and would start it).
    _ = world.edge.end();
    const label = try world.live();
    defer allocator.free(label);
    try expectEqualStrings("1.2.0", label);
}

test "Install updates automatically downloads a newer version in the background only when on, and it waits for the next start" {
    var world: SelfUpdate = undefined;
    try world.init();
    defer world.deinit();
    var state: engine_release.State = .{ .choice = .on, .checked_at = start, .newest = .of(far_version) };
    // Off (the default): a newer version known downloads nothing.
    update_notice.installer.poll(&state);
    try expect(!update_notice.installer.downloading());
    try expectEqual(@as(usize, 0), world.net.asked.items.len);
    // The daily check off: nothing either, the switch on or not.
    state.auto_install = true;
    state.choice = .off;
    update_notice.installer.poll(&state);
    try expectEqual(@as(usize, 0), world.net.asked.items.len);
    // Both on: one download, no restart; it goes in at the next start.
    state.choice = .on;
    update_notice.installer.poll(&state);
    try finishDownload(&state);
    try expectEqual(@as(usize, 0), world.closes);
    try expect(!update_run.restart.isRequested());
    try expect(world.has(update_engine.pending_name));
    try expect(std.mem.indexOf(u8, update_notice.installer.words(), "next time zigame starts") != null);
    // Once a run.
    update_notice.installer.poll(&state);
    try expect(!update_notice.installer.downloading());
    // The next start puts it in place.
    try expectEqual(update_run.Before.relaunch, world.edge.begin());
    const label = try world.live();
    defer allocator.free(label);
    try expectEqualStrings("1.2.0", label);
}

test "Go back in Settings asks for the kept version and closes the editor into it" {
    var world: SelfUpdate = undefined;
    try world.init();
    defer world.deinit();
    var words: std.Io.Writer.Allocating = .init(allocator);
    defer words.deinit();
    // An update made by this zigame keeps 1.1.0.
    try expect(try update_run.applyCommand(.{
        .allocator = allocator,
        .io = io,
        .found = &world.edge.found,
        .fetcher = world.net.fetcher(),
        .public_key = &world.public,
        .manifest_url = update_testing.list_url,
        .current_version = "1.1.0",
    }, &words.writer));
    update_notice.installer.current_version = "1.2.0";
    world.edge.current_version = "1.2.0";
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var rows: SettingsRows = .{ .state = .{ .choice = .on } };
    try harness.settle(&rows, 4);
    try expect(shown(&harness, update_notice.auto_tag));
    try expect(shown(&harness, update_notice.go_back_tag));
    try clickIn(&rows, &harness, update_notice.go_back_tag);
    try expectEqual(@as(usize, 1), world.closes);
    try expect(update_run.restart.isRequested());
    _ = world.edge.end();
    const label = try world.live();
    defer allocator.free(label);
    try expectEqualStrings("1.1.0", label);
}

test "a version that did not start twice is gone back from by itself, and the line says so once" {
    defer update_notice.shared = .{};
    resetChecker(null, null, start);
    var world: SelfUpdate = undefined;
    try world.init();
    defer world.deinit();
    const found = world.edge.install().?;
    try update_engine.writeMarker(allocator, io, found, update_engine.went_back_name, update_engine.WentBack{
        .zigame_engine_went_back = update_engine.format_version,
        .from = "1.2.0",
        .to = "1.1.0",
        .shown = false,
    });
    // A narrow chat: the words are cut, never the Dismiss button.
    var harness = try harness_mod.openShared(allocator, 400, 720);
    defer harness.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(.{ .choice = .off });
    defer fixture.deinit();
    try harness.settle(&fixture, 4);
    try expect(shown(&harness, update_notice.went_back_tag));
    try fixture.click(&harness, update_notice.went_back_dismiss_tag);
    try expect(!shown(&harness, update_notice.went_back_tag));
    // Gone for good: a new editor run reads it as shown.
    update_notice.installer.start_line_done = false;
    update_notice.installer.status = null;
    try expect(update_notice.installer.wentBack() == null);
}

test "an MSI update another zigame kept from installing is dropped, and the line says why once" {
    defer update_notice.shared = .{};
    resetChecker(null, null, start);
    var world: SelfUpdate = undefined;
    try world.init();
    defer world.deinit();
    // What the edge's start found: handed over twice, another zigame open.
    world.edge.started = .{ .outcome = .msi_gave_up };
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(.{ .choice = .off });
    defer fixture.deinit();
    try harness.settle(&fixture, 4);
    try expect(shown(&harness, update_notice.start_note_tag));
    try expect(std.mem.indexOf(u8, update_notice.installer.startNote().?, "stayed open") != null);
    try fixture.click(&harness, update_notice.start_note_dismiss_tag);
    try expect(!shown(&harness, update_notice.start_note_tag));
    try expect(update_notice.installer.startNote() == null);
}

test "a copy that updates by hand says why and offers Download only" {
    defer update_notice.shared = .{};
    resetChecker(null, null, start);
    var edge: update_run.Edge = .{ .allocator = allocator, .io = io, .found = .{ .none = .not_writable } };
    update_notice.installer = .{ .edge = &edge };
    defer update_notice.installer = .{};
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(.{ .choice = .on, .checked_at = start, .newest = .of(far_version), .page = .of(far_page) });
    defer fixture.deinit();
    try harness.settle(&fixture, 4);
    try expect(shown(&harness, update_notice.download_tag));
    try expect(!shown(&harness, update_notice.update_restart_tag));
    try expect(!update_notice.installer.updateAndRestart());
    try expect(std.mem.indexOf(u8, update_notice.installer.words(), "cannot be written") != null);
    var rows: SettingsRows = .{ .state = .{ .choice = .on } };
    try harness.settle(&rows, 4);
    try expect(shown(&harness, update_notice.install_words_tag));
    try expect(!shown(&harness, update_notice.auto_tag));
}

test "the update rows lint clean at 1.0 and 1.75" {
    defer update_notice.shared = .{};
    var world: SelfUpdate = undefined;
    try world.init();
    defer world.deinit();
    var words: std.Io.Writer.Allocating = .init(allocator);
    defer words.deinit();
    // A kept version, so Go back shows too.
    try expect(try update_run.applyCommand(.{
        .allocator = allocator,
        .io = io,
        .found = &world.edge.found,
        .fetcher = world.net.fetcher(),
        .public_key = &world.public,
        .manifest_url = update_testing.list_url,
        .current_version = "1.1.0",
    }, &words.writer));
    var body_buffer: [512]u8 = undefined;
    var github: FakeGitHub = .{ .body = release_tests.releaseBody(&body_buffer, far_version) };
    for ([_]f32{ 1, 1.75 }) |scale| {
        resetChecker(&github, null, start);
        update_notice.installer.status = null;
        var harness = try harness_mod.openShared(allocator, @intFromFloat(520 * scale), @intFromFloat(720 * scale));
        defer harness.deinit();
        harness.drawn = true;
        harness.scale = scale;
        var line: Fixture = undefined;
        try line.init(.{ .choice = .on, .checked_at = start, .newest = .of(far_version), .page = .of(far_page) });
        defer line.deinit();
        var rows: SettingsRows = .{ .state = .{ .choice = .on, .auto_install = true } };
        try expect(update_notice.shared.checkNow(.stable));
        try finish(&rows.state);
        inline for (.{ "self-line", "self-settings", "self-note" }) |name| {
            const body = if (comptime std.mem.eql(u8, name, "self-settings")) &rows else &line;
            // The start's own line: an MSI update another zigame held off.
            const note = comptime std.mem.eql(u8, name, "self-note");
            if (note) world.edge.started = .{ .outcome = .msi_gave_up };
            defer world.edge.started = .{ .outcome = .nothing };
            try harness.settle(body, 4);
            if (note) try expect(shown(&harness, update_notice.start_note_tag));
            var lint = try harness.lintUi(body, allocator);
            defer lint.findings.deinit();
            defer lint.dump.deinit();
            for (lint.findings.items) |finding| {
                std.debug.print("update {s} @{d}: {s}:{d} {s}: {s} ({s} in {s})\n", .{ name, scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message, finding.widget, finding.parent });
            }
            try expectEqual(@as(usize, 0), lint.findings.items.len);
            const pixels = try harness.readback(allocator);
            defer allocator.free(pixels);
            var path_buffer: [96]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/ui-review/update-{s}@{d}.png", .{ name, scale });
            try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, path);
        }
    }
}

/// Wait until the fake network has written part of the download and holds,
/// however long the installer's worker takes to get there; a download that
/// ended without pausing fails.
fn waitPaused(net: *update_testing.FakeNet) !void {
    var patience: Patience = .start(io, "the download to pause part way");
    while (true) {
        const ended = !update_notice.installer.downloading();
        if (net.paused.load(.acquire)) return;
        if (ended) return error.DownloadEndedWithoutPausing;
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
}

test "a download under way shows how much has arrived with Cancel, which stops it and brings the line back" {
    defer update_notice.shared = .{};
    for ([_]f32{ 1, 1.75 }) |scale| {
        resetChecker(null, null, start);
        var world: SelfUpdate = undefined;
        try world.init();
        defer world.deinit();
        world.net.pause_after = 10;
        var harness = try harness_mod.openShared(allocator, @intFromFloat(560 * scale), @intFromFloat(720 * scale));
        defer harness.deinit();
        harness.drawn = true;
        harness.scale = scale;
        var fixture: Fixture = undefined;
        try fixture.init(.{ .choice = .on, .checked_at = start, .newest = .of(far_version), .page = .of(far_page) });
        defer fixture.deinit();
        try harness.settle(&fixture, 4);
        try fixture.click(&harness, update_notice.update_restart_tag);
        // A failed check never leaves the worker held on the fake network.
        errdefer {
            world.net.go_on.store(true, .release);
            finishDownload(&fixture.state) catch {};
        }

        // Part way: the bar, the words and Cancel, and nothing else.
        try waitPaused(&world.net);
        try harness.settle(&fixture, 4);
        const progress = update_notice.installer.watch.progress();
        try expectEqual(@as(u64, 10), progress.received);
        try expectEqual(@as(u64, world.net.download.len), progress.total);
        try expect(shown(&harness, update_notice.progress_tag));
        try expect(shown(&harness, update_notice.cancel_tag));
        try expect(!shown(&harness, update_notice.update_restart_tag));
        try expect(!shown(&harness, update_notice.download_tag));
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("downloading @{d}: {s}:{d} {s}: {s} ({s} in {s})\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message, finding.widget, finding.parent });
        }
        try expectEqual(@as(usize, 0), lint.findings.items.len);
        // The fixture's download is a few bytes; the picture shows sizes a
        // real one has, while the download stays paused.
        update_notice.installer.watch.tellTotal(48_000_000);
        update_notice.installer.watch.tellReceived(12_345_678);
        try harness.settle(&fixture, 4);
        const pixels = try harness.readback(allocator);
        defer allocator.free(pixels);
        var path_buffer: [96]u8 = undefined;
        try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, try std.fmt.bufPrint(&path_buffer, ".zig-cache/ui-review/update-downloading@{d}.png", .{scale}));

        // Cancel: it stops at its next write, nothing waits, nothing closes,
        // and the line offers Update and restart again.
        try fixture.click(&harness, update_notice.cancel_tag);
        world.net.go_on.store(true, .release);
        try finishDownload(&fixture.state);
        try expectEqual(@as(usize, 0), world.closes);
        try expect(!update_run.restart.isRequested());
        try expect(!world.has(update_engine.pending_name));
        try expectEqualStrings("", update_notice.installer.words());
        try harness.settle(&fixture, 4);
        try expect(shown(&harness, update_notice.update_restart_tag));
        try expect(!shown(&harness, update_notice.cancel_tag));
    }
}

test "the download's words say how much of how much, once the size is known" {
    var buffer: [96]u8 = undefined;
    try expectEqualStrings("Downloading zigame 1.2.0…", update_notice.downloadWords(&buffer, "1.2.0", .{ .received = 0, .total = 0 }));
    try expectEqualStrings("Downloading zigame 1.2.0: 12.3 MB of 48.0 MB", update_notice.downloadWords(&buffer, "1.2.0", .{ .received = 12_345_678, .total = 48_000_000 }));
    // Never more than the whole.
    try expectEqualStrings("Downloading zigame 1.2.0: 1.0 MB of 1.0 MB", update_notice.downloadWords(&buffer, "1.2.0", .{ .received = 2_000_000, .total = 1_000_000 }));
}

test "a download under way finishes on its own copy of the install after the editor's window closed" {
    var world: SelfUpdate = undefined;
    try world.init();
    var hold: std.atomic.Value(bool) = .init(true);
    world.net.hold = &hold;
    const pending = try world.edge.install().?.workPath(allocator, update_engine.pending_name);
    defer allocator.free(pending);
    try expect(update_notice.installer.updateAndRestart());
    // The window closed while the download waits on the network: the editor
    // frees its edge (`Edge.deinit`) and stops polling.
    world.edge.deinit();
    hold.store(false, .release);
    var patience: Patience = .start(io, "the download on its own copy of the install");
    while (update_notice.installer.downloading()) {
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try expectEqual(update_engine.Outcome.staged, update_notice.installer.staged.outcome);
    try expect(update_testing.exists(pending));
    update_notice.installer = .{};
    update_run.restart.clear();
    world.net.deinit();
    world.sandbox.deinit();
}

// ─── The update channel ──────────────────────────────────────────────────────

const pre_version = "999.1.0-rc.1";
const pre_page = engine_release.page_prefix ++ "tag/v" ++ pre_version;

test "Offer betas and release candidates switches the channel; Check for updates and Release notes follow it" {
    defer update_notice.shared = .{};
    var latest_buffer: [512]u8 = undefined;
    var pre_buffer: [512]u8 = undefined;
    var github: FakeGitHub = .{
        .body = release_tests.releaseBody(&latest_buffer, far_version),
        .pre_body = release_tests.releaseBody(&pre_buffer, pre_version),
    };
    var links: update_notice.LinkRecorder = .{};
    resetChecker(&github, &links, start);
    var harness = try harness_mod.openShared(allocator, 640, 560);
    defer harness.deinit();
    var rows: SettingsRows = .{ .state = .{ .choice = .on, .checked_at = start, .newest = .of(far_version), .page = .of(far_page) } };
    try harness.settle(&rows, 3);
    try expect(shown(&harness, update_notice.channel_tag));
    try expectEqual(engine_release.Channel.stable, rows.state.channel);

    try clickIn(&rows, &harness, update_notice.channel_tag);
    try expectEqual(engine_release.Channel.pre_release, rows.state.channel);
    try expectEqual(@as(usize, 1), rows.changed);
    // What the stable channel said is forgotten; nothing was fetched yet.
    try expectEqual(@as(u8, 0), rows.state.newest.len);
    try expectEqual(@as(usize, 0), github.calls);
    // Before a check, Release notes opens every release.
    try clickIn(&rows, &harness, update_notice.notes_tag);
    try expectEqualStrings(engine_release.releases_page, links.opened());

    try clickIn(&rows, &harness, update_notice.check_now_tag);
    try finish(&rows.state);
    try harness.settle(&rows, 3);
    try expectEqualStrings(engine_release.pre_release_url, github.lastUrl());
    try expectEqualStrings(pre_version, rows.state.newest.slice());
    try clickIn(&rows, &harness, update_notice.notes_tag);
    try expectEqualStrings(pre_page, links.opened());

    // Off again: stable, and the release candidate it read is forgotten.
    try clickIn(&rows, &harness, update_notice.channel_tag);
    try expectEqual(engine_release.Channel.stable, rows.state.channel);
    try expectEqual(@as(u8, 0), rows.state.newest.len);
    try expectEqual(@as(usize, 2), rows.changed);
    try clickIn(&rows, &harness, update_notice.notes_tag);
    try expectEqualStrings(engine_release.latest_page, links.opened());
}

test "a check that read the channel the person has since left keeps nothing" {
    defer update_notice.shared = .{};
    var pre_buffer: [512]u8 = undefined;
    var github: FakeGitHub = .{ .pre_body = release_tests.releaseBody(&pre_buffer, pre_version) };
    resetChecker(&github, null, start);
    var state: engine_release.State = .{ .choice = .on, .channel = .pre_release };
    try expect(update_notice.shared.checkNow(state.channel));
    var patience: Patience = .start(io, "the update check's worker");
    while (update_notice.shared.running()) {
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    // Back to stable before the frame keeps the answer.
    try expect(engine_release.setChannel(&state, .stable));
    try expect(update_notice.shared.poll(&state, io));
    try expectEqualStrings(engine_release.pre_release_url, github.lastUrl());
    try expectEqual(@as(u8, 0), state.newest.len);
    try expectEqual(@as(i64, 0), state.checked_at);
    try expect(update_notice.shared.shown == null);
}

/// `world` serving `version` at the pre-release channel's list, and the
/// installer reading the channel's list rather than a test's.
fn servePreRelease(world: *SelfUpdate, version: []const u8) !void {
    world.net.deinit();
    world.net = .{ .list_at = update_engine.pre_release_manifest_url };
    try update_testing.serveRelease(&world.net, &world.sandbox, .windows_folder, version, .{ .version = version });
    update_notice.installer.manifest_url = null;
}

test "on the pre-release channel the automatic download reads channel-pre; back on stable the release candidate it staged never goes in" {
    var world: SelfUpdate = undefined;
    try world.init();
    defer world.deinit();
    try servePreRelease(&world, "1.2.0-rc.1");
    var state: engine_release.State = .{ .choice = .on, .channel = .pre_release, .checked_at = start, .newest = .of("1.2.0-rc.1"), .auto_install = true };
    update_notice.installer.poll(&state);
    try finishDownload(&state);
    try expect(world.net.askedFor(update_engine.pre_release_manifest_url));
    try expect(!world.net.askedFor(update_engine.latest_manifest_url));
    try expect(world.has(update_engine.pending_name));
    try expect(std.mem.indexOf(u8, update_notice.installer.words(), "next time zigame starts") != null);

    // The person turns betas and release candidates off before the next start.
    try expect(engine_release.setChannel(&state, .stable));
    update_notice.installer.poll(&state);
    try expect(!world.has(update_engine.pending_name));
    try expect(std.mem.indexOf(u8, update_notice.installer.words(), "will not go in") != null);
    // The next start puts nothing in place: 1.1.0 runs on.
    try expectEqual(update_run.Before.run, world.edge.begin());
    const label = try world.live();
    defer allocator.free(label);
    try expectEqualStrings("1.1.0", label);
}

test "turned back to stable while Update and restart downloads a release candidate: no restart, and it never goes in" {
    var world: SelfUpdate = undefined;
    try world.init();
    defer world.deinit();
    try servePreRelease(&world, "1.2.0-rc.1");
    var hold: std.atomic.Value(bool) = .init(true);
    world.net.hold = &hold;
    var state: engine_release.State = .{ .choice = .on, .channel = .pre_release, .checked_at = start, .newest = .of("1.2.0-rc.1") };
    update_notice.installer.poll(&state);
    try expect(update_notice.installer.updateAndRestart());
    try expect(update_notice.installer.downloading());
    try expect(engine_release.setChannel(&state, .stable));
    update_notice.installer.poll(&state);
    hold.store(false, .release);
    try finishDownload(&state);
    try expectEqual(@as(usize, 0), world.closes);
    try expect(!update_run.restart.isRequested());
    try expect(!world.has(update_engine.pending_name));
    try expect(world.net.askedFor(update_engine.pre_release_manifest_url));
}
