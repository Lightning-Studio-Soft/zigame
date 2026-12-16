//! **A newer zigame** (docs/EDITOR.md → "A newer zigame"; docs/PRIVACY.md).
//!
//! The editor's side of `package/engine_release.zig`:
//!
//! - **The question**, once: the first launch shows a card in the chat,
//!   "Check for new versions of zigame?", after the trust card (never over or
//!   before it). It is marked asked the moment it shows, so a card left
//!   unanswered never comes back and leaves the daily check off. Nothing but
//!   the person's click answers it: no tool reaches it.
//! - **The daily check**, when the person said yes: once per editor run, once
//!   a day, on a worker with its own `std.Io` (`Checker`), never holding up a
//!   frame; offline is silent.
//! - **The line** over the conversation when the newest version read is newer
//!   than this one: "zigame 1.0.1 is out", **Download** (the release page, in
//!   the browser) and **Dismiss** (that version only). Nothing installs.
//! - **Settings → General → Privacy**: the switch, **Check for updates** (a
//!   check now, whatever the switch: the click is the consent) with its result
//!   in words, and **Release notes** (the latest release's page).
//!
//! The state is the editor's own `editor.json` → `update_check`, which the
//! shell hands to the chat, the Settings sheet and the Session every frame.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const chat_pane = @import("chat_pane.zig");
const update = @import("../package/update.zig");
const engine_release = @import("../package/engine_release.zig");
const version = @import("../version.zig");

const ChatPane = chat_pane.ChatPane;
const State = engine_release.State;
const log = @import("../util/log.zig").scoped(.update_check);

/// The question card, and its two buttons.
pub const question_tag = "update.question";
pub const question_yes_tag = "update.question.yes";
pub const question_no_tag = "update.question.no";
/// The line over the conversation, and its two buttons.
pub const line_tag = "update.line";
pub const download_tag = "update.line.download";
pub const dismiss_tag = "update.line.dismiss";
/// Settings → General → Privacy: the switch, the check, its words, the links.
pub const daily_tag = "settings.update_daily";
pub const check_now_tag = "settings.update_check";
pub const notes_tag = "settings.update_notes";
pub const result_tag = "settings.update_result";
pub const result_download_tag = "settings.update_download";

pub const question_title = "Check for new versions of zigame?";
pub const question_body = "Once a day the editor asks GitHub which version is newest. It sends nothing else and installs nothing: a newer version shows a line here with a Download link.";
pub const yes_label = "Check once a day";
pub const no_label = "No thanks";
/// The chat's notes after an answer.
pub const yes_note = "The editor will check for a newer zigame once a day. Settings → General → Privacy turns it off.";
pub const no_note = "No version checks. Settings → General → Privacy has Check for updates, and turns the daily check on.";
pub const daily_label = "Check for new versions of zigame once a day";
pub const daily_caption = "Asks GitHub which version is newest; sends nothing else and installs nothing.";
pub const checking_words = "Checking…";

// ─── Where a link goes ───────────────────────────────────────────────────────

/// **Where Download and Release notes go in a test**: the browser belongs to
/// the person whose desktop runs the test, so a test points `Checker.links`
/// at one of these and reads the URL back (`chat_pane.LinkRecorder`'s shape).
pub const LinkRecorder = struct {
    buffer: [256]u8 = undefined,
    len: usize = 0,
    count: usize = 0,

    pub fn opened(self: *const LinkRecorder) []const u8 {
        return self.buffer[0..self.len];
    }

    fn keep(self: *LinkRecorder, url: []const u8) void {
        self.len = @min(url.len, self.buffer.len);
        @memcpy(self.buffer[0..self.len], url[0..self.len]);
        self.count += 1;
    }
};

/// Open `url` in the person's browser (or a test's recorder). Only the pages
/// `engine_release` keeps reach here: its own repository's releases.
pub fn openPage(url: []const u8) bool {
    if (!engine_release.validPage(url) and !std.mem.eql(u8, url, engine_release.latest_page)) return false;
    if (shared.links) |recorder| {
        recorder.keep(url);
        return true;
    }
    if (builtin.is_test) return false;
    return dvui.openURL(.{ .url = url });
}

// ─── The check, off the frame ────────────────────────────────────────────────

const Phase = enum(u8) { idle, running, done };

/// **One check at a time, on its own thread.** The worker reads GitHub
/// (`engine_release.fetchLatest`) and leaves what it got here; the frame loop
/// keeps it in `editor.json` (`poll`, on the UI thread). One per process
/// (`shared`), so a check outlives the project it started under.
pub const Checker = struct {
    phase: std.atomic.Value(u8) = .init(@backingInt(Phase.idle)),
    /// Written by the worker before `phase` turns `done`.
    fetched: engine_release.Fetched = .offline,
    /// The running (or finished) check is one a person asked for.
    manual: bool = false,
    /// The daily check has started in this run (UI thread only).
    daily_started: bool = false,
    /// What the last check a person asked for found, for Settings' words.
    shown: ?engine_release.Fetched = null,
    /// A test's fake GitHub; null is the network (and, in a test build, none).
    fetcher: ?update.Fetcher = null,
    /// A test's clock (unix seconds); null is the wall clock.
    now: ?i64 = null,
    /// A test's browser.
    links: ?*LinkRecorder = null,

    /// A check is under way.
    pub fn running(self: *const Checker) bool {
        return self.phase.load(.acquire) == @backingInt(Phase.running);
    }

    fn clock(self: *const Checker, io: std.Io) i64 {
        return self.now orelse std.Io.Timestamp.now(io, .real).toSeconds();
    }

    /// **The daily check**: at most once per run, when the person turned it
    /// on and a day has passed. True when it started.
    pub fn startDaily(self: *Checker, state: *const State, io: std.Io) bool {
        if (self.daily_started or state.choice != .on) return false;
        if (!engine_release.shouldFetch(state, self.clock(io), .daily)) return false;
        if (!self.start(false)) return false;
        self.daily_started = true;
        return true;
    }

    /// **Check for updates**: a check now, whatever the setting — the click
    /// is the consent. False while one is already under way.
    pub fn checkNow(self: *Checker) bool {
        self.shown = null;
        return self.start(true);
    }

    fn start(self: *Checker, manual: bool) bool {
        if (self.phase.load(.acquire) != @backingInt(Phase.idle)) return false;
        self.manual = manual;
        self.phase.store(@backingInt(Phase.running), .release);
        if (comptime builtin.single_threaded) {
            run(self);
            return true;
        }
        const thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
            log.warn("version check not started: {s}", .{@errorName(err)});
            self.fetched = .offline;
            self.phase.store(@backingInt(Phase.done), .release);
            return true;
        };
        thread.detach();
        return true;
    }

    fn run(self: *Checker) void {
        self.fetched = fetch(self.fetcher);
        self.phase.store(@backingInt(Phase.done), .release);
    }

    fn fetch(fake: ?update.Fetcher) engine_release.Fetched {
        if (fake) |given| return engine_release.fetchLatest(std.heap.page_allocator, given);
        if (builtin.is_test) return .offline;
        // A real (not single-threaded) Io: the request's budget races a timer.
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        defer threaded.deinit();
        var http = update.HttpFetcher{
            .allocator = std.heap.page_allocator,
            .io = threaded.io(),
            .budget_ms = engine_release.budget_ms,
            .user_agent = engine_release.user_agent,
        };
        return engine_release.fetchLatest(std.heap.page_allocator, http.fetcher());
    }

    /// **Keep a finished check** in `state` (the UI thread, once a frame).
    /// True on the frame one finished.
    pub fn poll(self: *Checker, state: *State, io: std.Io) bool {
        if (self.phase.load(.acquire) != @backingInt(Phase.done)) return false;
        engine_release.record(state, self.fetched, self.clock(io));
        if (self.manual) self.shown = self.fetched;
        log.info("version check: {s}", .{@tagName(engine_release.verdict(self.fetched, version.engine))});
        self.phase.store(@backingInt(Phase.idle), .release);
        return true;
    }
};

/// The editor's one checker.
pub var shared: Checker = .{};

// ─── The question ────────────────────────────────────────────────────────────

/// The person's answer on the card.
pub const Answer = enum { daily, no_thanks };

/// **Raise the question**: the first frame the chat may show it (no trust
/// card up) with the setting never asked, mark it asked — "off" — at once, so
/// it is never shown twice, and keep the card up for this run.
pub fn raiseQuestion(self: *ChatPane) void {
    const state = self.update_check orelse return;
    if (self.trust_prompt != null or state.choice != .not_asked) return;
    state.choice = .off;
    self.update_question = true;
}

/// The card, after the trust card; the answer on the frame a button is pressed.
pub fn drawQuestion(self: *ChatPane) void {
    raiseQuestion(self);
    if (!self.update_question or self.trust_prompt != null) return;
    const answer = drawQuestionCard() orelse return;
    answerQuestion(self, answer);
}

/// Keep the answer and say so in the chat.
pub fn answerQuestion(self: *ChatPane, answer: Answer) void {
    self.update_question = false;
    if (self.update_check) |state| state.choice = if (answer == .daily) .on else .off;
    self.convo.appendSystem(if (answer == .daily) yes_note else no_note) catch {};
}

fn drawQuestionCard() ?Answer {
    const theme = ds.tokens.current;
    var answer: ?Answer = null;
    var frame = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .tag = question_tag });
    defer frame.deinit();
    var card = ds.card(@src()).variant(.outlined).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
    defer card.deinit();
    ds.label(@src(), question_title).style(.title).padding(0).draw();
    theme_dvui.words(@src(), question_body, .{
        .padding = dvui.Rect.all(0),
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme.text_secondary },
    });
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
    defer row.deinit();
    if (ds.button(@src(), yes_label).variant(.filled).size(.sm).tag(question_yes_tag).draw()) answer = .daily;
    if (ds.button(@src(), no_label).variant(.outlined).size(.sm).tag(question_no_tag).draw()) answer = .no_thanks;
    return answer;
}

// ─── The line ────────────────────────────────────────────────────────────────

/// The version the line names, or null when it is not up.
pub fn lineVersion(self: *const ChatPane) ?[]const u8 {
    const state = self.update_check orelse return null;
    return engine_release.bannerVersion(state, version.engine);
}

/// The line is up.
pub fn lineShown(self: *const ChatPane) bool {
    return lineVersion(self) != null;
}

/// **"zigame 1.0.1 is out"**, with Download and Dismiss, over the conversation.
pub fn drawLine(self: *ChatPane) void {
    const newest = lineVersion(self) orelse return;
    const state = self.update_check.?;
    const theme = ds.tokens.current;
    var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
        .expand = .horizontal,
        .padding = ds.paddingXY(layout.snap(theme.space_md), layout.snap(theme.space_2xs)),
        .min_size_content = .{ .w = 0, .h = layout.control_height },
        .background = true,
        .color_fill = .{ .color = theme.surface_1 },
        .border = .{ .h = layout.snap(theme.border_width) },
        .color_border = .{ .color = theme.border_subtle },
        .tag = line_tag,
    });
    defer line.deinit();
    var buffer: [64]u8 = undefined;
    // A version number in a short line: cut, if ever, at the end.
    theme_dvui.oneLine(@src(), engine_release.Verdict.newer.sentence(&buffer, version.engine, newest), .{}, .{
        .expand = .horizontal,
        .gravity_y = 0.5,
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = theme.text_primary },
    });
    if (layout.button(@src(), "Download", .filled).tag(download_tag).gravityY(0.5).draw()) {
        if (!openPage(state.downloadPage())) self.convo.appendSystem("the browser could not be opened from here; the page is " ++ engine_release.latest_page) catch {};
    }
    if (layout.button(@src(), "Dismiss", .ghost).tag(dismiss_tag).gravityY(0.5).draw()) {
        state.dismissed = state.newest;
    }
}

// ─── Settings → General → Privacy ────────────────────────────────────────────

/// The switch, **Check for updates**, its words and the release links.
/// True when the setting changed (the sheet saves).
pub fn drawSettings(state: *State) bool {
    const theme = ds.tokens.current;
    var changed = false;
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
        });
        defer row.deinit();
        var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .min_size_content = .{ .w = 0, .h = layout.control_height },
            .gravity_y = 0.5,
            .tag = daily_tag,
        });
        defer cell.deinit();
        var daily = state.choice == .on;
        if (ds.checkbox(@src(), &daily).size(.sm).label(daily_label).draw()) {
            state.choice = if (daily) .on else .off;
            changed = true;
        }
    }
    theme_dvui.words(@src(), daily_caption, .{
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.weak) },
    });
    const result = resultWords(state);
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
        });
        defer row.deinit();
        if (layout.button(@src(), "Check for updates", .outlined).tag(check_now_tag).gravityY(0.5).draw()) {
            _ = shared.checkNow();
        }
        if (layout.button(@src(), "Release notes", .ghost).tag(notes_tag).gravityY(0.5).draw()) {
            _ = openPage(engine_release.latest_page);
        }
        // Download sits with the buttons, last, not beside the words: a
        // button after a sentence of its own width made a near-miss column
        // with Release notes in the row above (`ui_lint`'s column rule).
        if (result.newer and layout.button(@src(), "Download", .filled).tag(result_download_tag).gravityY(0.5).draw()) {
            _ = openPage(state.downloadPage());
        }
    }
    if (result.words) |words| {
        var line = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .tag = result_tag });
        defer line.deinit();
        theme_dvui.words(@src(), words, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
        });
    }
    return changed;
}

/// What **Check for updates** found, in words (null before a check), and
/// whether it was a newer version (Download shows).
fn resultWords(state: *const State) struct { words: ?[]const u8, newer: bool } {
    if (shared.running() and shared.manual) return .{ .words = checking_words, .newer = false };
    const fetched = shared.shown orelse return .{ .words = null, .newer = false };
    const said = engine_release.verdict(fetched, version.engine);
    return .{ .words = said.sentence(&result_buffer, version.engine, state.newest.slice()), .newer = said == .newer };
}

/// The result's words outlive the frame they are formatted in.
var result_buffer: [96]u8 = undefined;

test {
    _ = @import("update_notice_tests.zig");
}
