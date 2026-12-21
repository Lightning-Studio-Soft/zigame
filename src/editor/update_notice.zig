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
//!   than this one: "zigame 1.0.1 is out", **Update and restart** (a copy that
//!   updates itself: `Installer`), **Download** (the release page, in the
//!   browser) and **Dismiss** (that version only). Once after a version on
//!   trial did not start twice, the line says zigame went back.
//! - **Settings → General → Privacy**: the switch, **Check for updates** (a
//!   check now, whatever the switch: the click is the consent) with its result
//!   in words, and **Release notes** (the latest release's page); for a copy
//!   that updates itself, **Install updates automatically** and **Go back to
//!   <version>**, else why it updates by hand.
//!
//! The state is the editor's own `editor.json` → `update_check`, which the
//! shell hands to the chat, the Settings sheet and the Session every frame.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const motion = @import("motion.zig");
const theme_dvui = @import("theme_dvui.zig");
const chat_pane = @import("chat_pane.zig");
const update = @import("../package/update.zig");
const engine_release = @import("../package/engine_release.zig");
const version = @import("../version.zig");
const update_engine = @import("../package/update_engine.zig");
const update_swap = @import("../package/update_engine_swap.zig");
const update_run = @import("../package/update_engine_run.zig");
const engine_update_ops = @import("../ops/engine_update_ops.zig");
const blocking_io = @import("../util/blocking_io.zig");
const sdl3 = @import("sdl3");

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
/// While a download runs: how much has arrived, as a bar, and Cancel.
pub const progress_tag = "update.line.progress";
pub const cancel_tag = "update.line.cancel";
/// Settings → General → Privacy: the switch, the check, its words, the links.
pub const daily_tag = "settings.update_daily";
pub const check_now_tag = "settings.update_check";
pub const notes_tag = "settings.update_notes";
pub const result_tag = "settings.update_result";
pub const result_download_tag = "settings.update_download";
/// zigame updating itself: the line's button, the went-back line, and
/// Settings' switch, button, Go back and words.
pub const update_restart_tag = "update.line.update";
pub const went_back_tag = "update.went_back";
pub const went_back_dismiss_tag = "update.went_back.dismiss";
pub const start_note_tag = "update.start_note";
pub const start_note_dismiss_tag = "update.start_note.dismiss";
pub const auto_tag = "settings.update_auto";
pub const settings_update_tag = "settings.update_apply";
pub const go_back_tag = "settings.update_go_back";
pub const install_words_tag = "settings.update_install_words";
/// The update channel's switch (`engine_release.Channel`).
pub const channel_tag = "settings.update_channel";
pub const update_label = "Update and restart";
pub const auto_label = "Install updates automatically";
pub const auto_caption = "With the daily check on, a newer zigame downloads in the background and goes in the next time zigame starts. Your projects keep the engine version they name.";

pub const question_title = "Check for new versions of zigame?";
pub const question_body = "Once a day the editor asks GitHub which version is newest. It sends nothing else and installs nothing on its own: a newer version shows a line here.";
pub const yes_label = "Check once a day";
pub const no_label = "No thanks";
/// The chat's notes after an answer.
pub const yes_note = "The editor will check for a newer zigame once a day. Settings → General → Privacy turns it off.";
pub const no_note = "No version checks. Settings → General → Privacy has Check for updates, and turns the daily check on.";
pub const daily_label = "Check for new versions of zigame once a day";
pub const daily_caption = "Asks GitHub which version is newest and sends nothing else.";
pub const checking_words = "Checking…";
pub const channel_label = "Offer betas and release candidates";
pub const channel_caption = "They come before a full release and can be unfinished. Turned off, the next version offered is a full release newer than this one.";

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
    const listed = std.mem.eql(u8, url, engine_release.latest_page) or std.mem.eql(u8, url, engine_release.releases_page);
    if (!engine_release.validPage(url) and !listed) return false;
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
/// (`engine_release.fetchChannel`) and leaves what it got here; the frame loop
/// keeps it in `editor.json` (`poll`, on the UI thread). One per process
/// (`shared`), so a check outlives the project it started under.
pub const Checker = struct {
    phase: std.atomic.Value(u8) = .init(@backingInt(Phase.idle)),
    /// Written by the worker before `phase` turns `done`.
    fetched: engine_release.Fetched = .offline,
    /// The channel the running (or finished) check reads: an answer kept only
    /// while it is still the person's (`poll`).
    channel: engine_release.Channel = .stable,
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
        if (!self.start(false, state.channel)) return false;
        self.daily_started = true;
        return true;
    }

    /// **Check for updates**: a check now, whatever the setting — the click
    /// is the consent; it reads `channel`, the person's. False while one is
    /// already under way.
    pub fn checkNow(self: *Checker, channel: engine_release.Channel) bool {
        self.shown = null;
        return self.start(true, channel);
    }

    fn start(self: *Checker, manual: bool, channel: engine_release.Channel) bool {
        if (self.phase.load(.acquire) != @backingInt(Phase.idle)) return false;
        self.manual = manual;
        self.channel = channel;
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
        self.fetched = fetch(self.fetcher, self.channel);
        self.phase.store(@backingInt(Phase.done), .release);
    }

    fn fetch(fake: ?update.Fetcher, channel: engine_release.Channel) engine_release.Fetched {
        if (fake) |given| return engine_release.fetchChannel(std.heap.page_allocator, given, channel);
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
        return engine_release.fetchChannel(std.heap.page_allocator, http.fetcher(), channel);
    }

    /// **Keep a finished check** in `state` (the UI thread, once a frame).
    /// True on the frame one finished.
    pub fn poll(self: *Checker, state: *State, io: std.Io) bool {
        // zigame updating itself keeps its own work on the same frame.
        if (self == &shared) installer.poll(state);
        if (self.phase.load(.acquire) != @backingInt(Phase.done)) return false;
        if (self.channel != state.channel) {
            // The person changed the channel while it ran: what it read is
            // the other channel's answer, so nothing is kept or shown.
            log.info("version check: read the {s} channel, which is no longer the person's", .{self.channel.word()});
            self.phase.store(@backingInt(Phase.idle), .release);
            return true;
        }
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
    // It fades in (docs/EDITOR.md → "Motion"); an answer takes it on the click.
    const fade = motion.fadeIn("update_question", .sheet);
    defer fade.restore();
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

/// The line is up: a newer version, the went-back line or the start's note.
pub fn lineShown(self: *const ChatPane) bool {
    return lineVersion(self) != null or installer.wentBack() != null or installer.startNote() != null;
}

/// **"zigame 1.0.1 is out"**, with Update and restart (when this copy updates
/// itself), Download and Dismiss, over the conversation. Or, once after a
/// version on trial did not start twice, the line that says so.
pub fn drawLine(self: *ChatPane) void {
    if (!lineShown(self)) return;
    // It fades in (docs/EDITOR.md → "Motion"), whichever of the three lines it
    // is; Dismiss takes it on the click.
    const fade = motion.fadeIn("update_line", .menu);
    defer fade.restore();
    if (installer.wentBack()) |status| return drawWentBack(status);
    if (installer.startNote()) |note| return drawStartNote(note);
    const newest = lineVersion(self) orelse return;
    const state = self.update_check.?;
    var line = lineBox();
    defer line.deinit();
    var buffer: [96]u8 = undefined;
    if (installer.downloading()) {
        // How much has arrived, of how much, and Cancel: nothing else while
        // it runs.
        const progress = installer.watch.progress();
        // A version number and two sizes in a short line: cut, if ever, at the end.
        theme_dvui.oneLine(@src(), downloadWords(&buffer, newest, progress), .{}, lineWords());
        drawProgress(progress);
        if (layout.button(@src(), "Cancel", .outlined).tag(cancel_tag).gravityY(0.5).draw()) installer.cancel();
        // The bar moves while nothing else does.
        dvui.refresh(null, @src(), null);
        return;
    }
    const said = installer.words();
    // A version number in a short line: cut, if ever, at the end.
    theme_dvui.oneLine(@src(), if (said.len > 0) said else engine_release.Verdict.newer.sentence(&buffer, version.engine, newest), .{}, lineWords());
    const self_updating = installer.install() != null;
    if (self_updating and !installer.downloading() and
        layout.button(@src(), update_label, .filled).tag(update_restart_tag).gravityY(0.5).draw())
    {
        _ = installer.updateAndRestart();
    }
    if (layout.button(@src(), "Download", if (self_updating) .outlined else .filled).tag(download_tag).gravityY(0.5).draw()) {
        if (!openPage(state.downloadPage())) self.convo.appendSystem("the browser could not be opened from here; the page is " ++ engine_release.latest_page) catch {};
    }
    if (layout.button(@src(), "Dismiss", .ghost).tag(dismiss_tag).gravityY(0.5).draw()) {
        state.dismissed = state.newest;
    }
}

fn drawWentBack(status: update_swap.Status) void {
    var line = lineBox();
    defer line.deinit();
    var buffer: [160]u8 = undefined;
    const words = std.fmt.bufPrint(&buffer, "zigame {s} did not start twice, so zigame {s} opened instead.", .{ status.went_back_from.slice(), status.went_back_to.slice() }) catch "zigame went back to the version before the update.";
    // Dismiss first, packed from the right: an ellipsized label still asks
    // for its whole text, so drawn last on a narrow chat the button was the
    // one pushed off. Packed first it keeps its width and the words are cut.
    if (layout.button(@src(), "Dismiss", .ghost).tag(went_back_dismiss_tag).gravityX(1).gravityY(0.5).draw()) installer.dismissWentBack();
    // Two version numbers in a short line: cut, if ever, at the end.
    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5, .tag = went_back_tag });
    theme_dvui.oneLine(@src(), words, .{}, lineWords());
    cell.deinit();
}

fn drawStartNote(note: []const u8) void {
    var line = lineBox();
    defer line.deinit();
    // Dismiss first, packed from the right, as on the went-back line.
    if (layout.button(@src(), "Dismiss", .ghost).tag(start_note_dismiss_tag).gravityX(1).gravityY(0.5).draw()) installer.start_line_done = true;
    // One line, like the went-back line: cut, if ever, at the end.
    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5, .tag = start_note_tag });
    theme_dvui.oneLine(@src(), note, .{}, lineWords());
    cell.deinit();
}

/// "Downloading zigame 1.2.0: 12.3 MB of 48.0 MB"; before the signed list
/// gives the size, "Downloading zigame 1.2.0…".
pub fn downloadWords(buffer: []u8, newest: []const u8, progress: update.Watch.Progress) []const u8 {
    if (progress.total == 0) return std.fmt.bufPrint(buffer, "Downloading zigame {s}…", .{newest}) catch buffer[0..0];
    return std.fmt.bufPrint(buffer, "Downloading zigame {s}: {d:.1} MB of {d:.1} MB", .{ newest, megabytes(@min(progress.received, progress.total)), megabytes(progress.total) }) catch buffer[0..0];
}

fn megabytes(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / 1_000_000;
}

/// How much of the download has arrived, as a bar the width of a button: the
/// part arrived, then the rest of the track, side by side.
pub fn drawProgress(progress: update.Watch.Progress) void {
    const theme = ds.tokens.current;
    const fraction: f32 = if (progress.total == 0) 0 else @floatCast(@min(1, @as(f64, @floatFromInt(progress.received)) / @as(f64, @floatFromInt(progress.total))));
    const width = layout.snap(96);
    const height = layout.snap(theme.space_2xs);
    const radius: dvui.Corner = .round(height / 2);
    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_y = 0.5,
        .min_size_content = .{ .w = width, .h = height },
        .max_size_content = .{ .w = width, .h = height },
        .tag = progress_tag,
    });
    defer bar.deinit();
    const filled = if (fraction <= 0) 0 else @min(width, @max(height, width * fraction));
    if (filled > 0) {
        const whole = filled >= width;
        var arrived = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .min_size_content = .{ .w = filled, .h = height },
            .max_size_content = .{ .w = filled, .h = height },
            .background = true,
            .color_fill = .{ .color = theme.accent },
            .corners = .{ .tl = radius, .bl = radius, .tr = if (whole) radius else .square, .br = if (whole) radius else .square },
        });
        arrived.deinit();
    }
    if (filled < width) {
        var rest = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .min_size_content = .{ .h = height },
            .max_size_content = .{ .w = width - filled, .h = height },
            .background = true,
            .color_fill = .{ .color = theme.surface_3 },
            .corners = .{ .tl = if (filled > 0) .square else radius, .bl = if (filled > 0) .square else radius, .tr = radius, .br = radius },
        });
        rest.deinit();
    }
}

fn lineBox() *dvui.BoxWidget {
    const theme = ds.tokens.current;
    return dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
        .expand = .horizontal,
        .padding = ds.paddingXY(layout.snap(theme.space_md), layout.snap(theme.space_2xs)),
        .min_size_content = .{ .w = 0, .h = layout.control_height },
        .background = true,
        .color_fill = .{ .color = theme.surface_1 },
        .border = .{ .h = layout.snap(theme.border_width) },
        .color_border = .{ .color = theme.border_subtle },
        .tag = line_tag,
    });
}

fn lineWords() dvui.Options {
    const theme = ds.tokens.current;
    return .{
        .expand = .horizontal,
        .gravity_y = 0.5,
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = theme.text_primary },
    };
}

// ─── Settings → General → Privacy ────────────────────────────────────────────

/// The switch, the channel, **Check for updates**, its words and the release
/// links.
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
    if (drawChannelSettings(state)) changed = true;
    if (drawInstallSettings(state)) changed = true;
    const result = resultWords(state);
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
        });
        defer row.deinit();
        if (layout.button(@src(), "Check for updates", .outlined).tag(check_now_tag).gravityY(0.5).draw()) {
            _ = shared.checkNow(state.channel);
        }
        if (layout.button(@src(), "Release notes", .ghost).tag(notes_tag).gravityY(0.5).draw()) {
            _ = openPage(state.notesPage());
        }
        // Download sits with the buttons, last, not beside the words: a
        // button after a sentence of its own width made a near-miss column
        // with Release notes in the row above (`ui_lint`'s column rule).
        const self_updating = installer.install() != null;
        if (result.newer and self_updating and !installer.downloading() and
            layout.button(@src(), update_label, .filled).tag(settings_update_tag).gravityY(0.5).draw())
        {
            _ = installer.updateAndRestart();
        }
        if (result.newer and layout.button(@src(), "Download", if (self_updating) .outlined else .filled).tag(result_download_tag).gravityY(0.5).draw()) {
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
    // Under the answer it belongs with, not between the buttons and it.
    drawGoBack();
    return changed;
}

/// **Offer betas and release candidates** (`engine_release.Channel`): the
/// check, Update and restart and the automatic download read the channel's
/// lists. True when the setting changed.
fn drawChannelSettings(state: *State) bool {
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
            .tag = channel_tag,
        });
        defer cell.deinit();
        var pre_release = state.channel == .pre_release;
        if (ds.checkbox(@src(), &pre_release).size(.sm).label(channel_label).draw()) {
            changed = engine_release.setChannel(state, if (pre_release) .pre_release else .stable);
        }
    }
    theme_dvui.words(@src(), channel_caption, .{
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.weak) },
    });
    return changed;
}

/// **Install updates automatically**, or why this copy updates by hand.
/// True when the setting changed.
fn drawInstallSettings(state: *State) bool {
    const theme = ds.tokens.current;
    if (installer.notHere()) |why| {
        var buffer: [160]u8 = undefined;
        const words = std.fmt.bufPrint(&buffer, "Update and restart is not offered here: {s}.", .{why.describe()}) catch why.describe();
        var line = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .tag = install_words_tag });
        defer line.deinit();
        theme_dvui.words(@src(), words, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.weak) },
        });
        return false;
    }
    if (installer.install() == null) return false;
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
            .tag = auto_tag,
        });
        defer cell.deinit();
        var automatic = state.auto_install;
        if (ds.checkbox(@src(), &automatic).size(.sm).label(auto_label).draw()) {
            state.auto_install = automatic;
            changed = true;
        }
    }
    theme_dvui.words(@src(), auto_caption, .{
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.weak) },
    });
    return changed;
}

/// **Go back to <version>** (the version the last update replaced), and the
/// words about the last attempt.
fn drawGoBack() void {
    if (installer.install() == null) return;
    const theme = ds.tokens.current;
    const status = installer.readStatus();
    if (status.previous.len > 0 and !installer.downloading()) {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
        });
        defer row.deinit();
        var buffer: [64]u8 = undefined;
        const label = std.fmt.bufPrint(&buffer, "Go back to {s}", .{status.previous.slice()}) catch "Go back";
        if (layout.button(@src(), label, .outlined).tag(go_back_tag).gravityY(0.5).draw()) _ = installer.goBack();
    }
    const said = installer.words();
    if (said.len == 0) return;
    var line = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .tag = install_words_tag });
    defer line.deinit();
    theme_dvui.words(@src(), said, .{
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.primary) },
    });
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

// ─── Updating zigame itself ──────────────────────────────────────────────────

/// What `Installer` is doing.
const Work = enum(u8) { idle, downloading, done };

/// **Update and restart, Go back and the automatic download**, the editor's
/// side of `package/update_engine*.zig` (docs/PACKAGING.md → "zigame updates
/// itself"). The download runs on its own thread with its own `std.Io`; the
/// UI thread (`poll`, from `Checker.poll` once a frame) keeps what it found
/// and, for **Update and restart**, closes the editor the way its close
/// button does: the command line's `Edge.end` puts the new version in place
/// and starts it. Nothing downloads before the person's click, or before they
/// turned **Install updates automatically** on.
pub const Installer = struct {
    work: std.atomic.Value(u8) = .init(@backingInt(Work.idle)),
    /// Written by the worker before `work` turns `done`.
    staged: update_engine.Staged = .{ .outcome = .up_to_date },
    /// The download under way was a click: restart once it is in.
    restart_after: bool = false,
    /// The automatic download started in this run.
    auto_started: bool = false,
    /// The went-back line was dismissed or the start's line was read.
    start_line_done: bool = false,
    /// The ops' door is registered (`engine_update_ops.registered`).
    registered: bool = false,
    /// Words about the last attempt (the line and Settings show them).
    words_buffer: [240]u8 = undefined,
    words_len: usize = 0,
    /// What waits and what is kept (read when something changed).
    status: ?update_swap.Status = null,
    /// A test's edge; null is the editor's (`Edge.current`).
    edge: ?*update_run.Edge = null,
    /// A test's fake GitHub; null is the network (and, in a test build, none).
    fetcher: ?update.Fetcher = null,
    /// A test's key and list; null is the built-in key and GitHub's list.
    public_key: ?[]const u8 = null,
    manifest_url: ?[]const u8 = null,
    current_version: []const u8 = version.engine,
    /// macOS: a test's codesign; null is the real check.
    app_check: ?update_engine.AppCheck = null,
    /// A test's window: counts the closes instead of closing.
    closes: ?*usize = null,
    /// The person's channel as the last frame read it (`poll`): the list a
    /// download started now reads.
    channel: engine_release.Channel = .stable,
    /// How much of the download has arrived, and its Cancel (reset for each).
    watch: update.Watch = .{},

    fn edgeOf(self: *const Installer) ?*update_run.Edge {
        return self.edge orelse update_run.Edge.current;
    }

    /// This copy's install, or null when it updates by hand (or this host
    /// is not the editor).
    pub fn install(self: *const Installer) ?*const update_engine.Install {
        const edge = self.edgeOf() orelse return null;
        return edge.install();
    }

    /// Why this copy updates by hand, when the editor knows it.
    pub fn notHere(self: *const Installer) ?update_engine.NotHere {
        const edge = self.edgeOf() orelse return null;
        return switch (edge.found) {
            .install => null,
            .none => |why| why,
        };
    }

    /// A download is under way.
    pub fn downloading(self: *const Installer) bool {
        return self.work.load(.acquire) == @backingInt(Work.downloading);
    }

    /// **Cancel** on the line: the download stops at its next write and what
    /// arrived is deleted; the line says the version is out again.
    pub fn cancel(self: *Installer) void {
        if (!self.downloading()) return;
        self.restart_after = false;
        self.watch.cancel();
    }

    /// The words about the last attempt ("" when none).
    pub fn words(self: *const Installer) []const u8 {
        return self.words_buffer[0..self.words_len];
    }

    fn say(self: *Installer, comptime format: []const u8, arguments: anytype) void {
        const written = std.fmt.bufPrint(&self.words_buffer, format, arguments) catch self.words_buffer[0..0];
        self.words_len = written.len;
    }

    /// What waits and what is kept, read once and again after a change.
    pub fn readStatus(self: *Installer) update_swap.Status {
        if (self.status) |known| return known;
        const found = self.install() orelse return .{};
        const read = update_swap.readStatus(std.heap.page_allocator, ioOf(self), found);
        self.status = read;
        return read;
    }

    fn ioOf(self: *const Installer) std.Io {
        const edge = self.edgeOf().?;
        return edge.io;
    }

    /// **Update and restart**: download, check and stage the newest release
    /// for this install, then close the editor; it comes back as the new
    /// version. False (with words) when it cannot start.
    pub fn updateAndRestart(self: *Installer) bool {
        const edge = self.edgeOf() orelse {
            self.say("{s}", .{update_engine.NotHere.other_layout.describe()});
            return false;
        };
        if (self.install() == null) {
            self.say("{s}", .{self.notHere().?.describe()});
            return false;
        }
        if (self.downloading()) {
            // The automatic download becomes this click's.
            self.restart_after = true;
            return true;
        }
        if (edge.othersOpen()) {
            self.say("Another zigame window of this install is open: close it, then Update and restart.", .{});
            return false;
        }
        return self.start(true);
    }

    /// **Go back to <version>**: the version the last update replaced, kept
    /// on disk; the editor closes and that version starts.
    pub fn goBack(self: *Installer) bool {
        const found = self.install() orelse return false;
        if (self.downloading()) return false;
        const edge = self.edgeOf().?;
        if (edge.othersOpen()) {
            self.say("Another zigame window of this install is open: close it, then Go back.", .{});
            return false;
        }
        const previous = update_swap.requestGoBack(std.heap.page_allocator, edge.io, found) catch null orelse {
            self.say("No earlier zigame is kept here.", .{});
            return false;
        };
        self.status = null;
        self.say("Going back to zigame {s}…", .{previous.slice()});
        self.restartNow();
        return true;
    }

    /// What a download's worker owns: its own copy of the install, since the
    /// editor's window may close (and free its edge) while it runs.
    const Job = struct {
        installer: *Installer,
        install: update_engine.Install,
        /// Started by itself, not by a click: the version this install went
        /// back from is skipped.
        auto: bool,
        /// The channel whose list it reads, as it was when it started.
        channel: engine_release.Channel,
    };

    fn start(self: *Installer, restart_after: bool) bool {
        if (self.work.load(.acquire) != @backingInt(Work.idle)) return false;
        const found = self.install() orelse return false;
        const job = std.heap.page_allocator.create(Job) catch return false;
        job.* = .{
            .installer = self,
            .install = found.clone(std.heap.page_allocator) catch {
                std.heap.page_allocator.destroy(job);
                return false;
            },
            .auto = !restart_after,
            .channel = self.channel,
        };
        self.restart_after = restart_after;
        self.watch = .{};
        self.say("Downloading zigame…", .{});
        self.work.store(@backingInt(Work.downloading), .release);
        if (comptime builtin.single_threaded) {
            runDownload(job);
            return true;
        }
        const thread = std.Thread.spawn(.{}, runDownload, .{job}) catch |err| {
            log.warn("update not started: {s}", .{@errorName(err)});
            job.install.deinit(std.heap.page_allocator);
            std.heap.page_allocator.destroy(job);
            self.staged = .{ .outcome = .download_failed };
            self.work.store(@backingInt(Work.done), .release);
            return true;
        };
        thread.detach();
        return true;
    }

    fn runDownload(job: *Job) void {
        const self = job.installer;
        self.staged = download(self, &job.install, job.auto, job.channel);
        job.install.deinit(std.heap.page_allocator);
        std.heap.page_allocator.destroy(job);
        self.work.store(@backingInt(Work.done), .release);
    }

    fn download(self: *Installer, found: *const update_engine.Install, auto: bool, channel: engine_release.Channel) update_engine.Staged {
        // A worker's own `Io`: the Session's is single-caller, and the
        // request's budget races a timer. It spawns (macOS's codesign), so
        // it carries the process's environment.
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        defer threaded.deinit();
        blocking_io.inheritProcessEnviron(&threaded);
        const worker_io = threaded.io();
        // The version this install went back from (by itself, or by the
        // person's Go back) is not downloaded again by itself; a click
        // installs it.
        const skip: engine_release.Version = if (auto) update_swap.readStatus(std.heap.page_allocator, worker_io, found).went_back_from else .{};
        var http: update.HttpFetcher = undefined;
        const fetcher = self.fetcher orelse if (builtin.is_test)
            return .{ .outcome = .unreachable_list }
        else
            update_run.httpFetcher(&http, std.heap.page_allocator, worker_io);
        return update_engine.stage(.{
            .allocator = std.heap.page_allocator,
            .io = worker_io,
            .fetcher = fetcher,
            .install = found,
            .public_key = self.public_key orelse update_engine.public_key,
            .manifest_url = self.manifest_url orelse update_engine.manifestUrl(channel),
            .current_version = self.current_version,
            .skip = skip.slice(),
            .app_check = self.app_check,
            .watch = &self.watch,
        });
    }

    fn restartNow(self: *Installer) void {
        update_run.restart.request();
        if (self.closes) |count| {
            count.* += 1;
            return;
        }
        if (builtin.is_test) return;
        // The window's close button's path: the editor closes as it always
        // does, and the command line's `Edge.end` takes over.
        sdl3.events.push(.{ .quit = .{ .common = .{ .timestamp = 0 } } }) catch |err| {
            log.err("the editor could not close for the update: {s}", .{@errorName(err)});
        };
    }

    /// **Once a frame** (UI thread): end a lasting start's trial, start the
    /// automatic download when it is on and a newer version is known, and
    /// keep a finished download: restart for a click, wait for the next
    /// start otherwise. On `stable`, a pre-release waiting for the next start
    /// is dropped (the person turned betas and release candidates off).
    pub fn poll(self: *Installer, state: *const State) void {
        self.channel = state.channel;
        const edge = self.edgeOf() orelse return;
        if (!self.registered and self.edge == null) {
            engine_update_ops.registered = self.updater();
            self.registered = true;
        }
        edge.confirmIfLasted();
        if (self.work.load(.acquire) == @backingInt(Work.done)) {
            self.finishDownload();
        } else if (self.wantsAuto(state)) {
            self.auto_started = true;
            _ = self.start(false);
        } else if (self.channel == .stable and !self.downloading()) {
            self.dropPreRelease();
        }
    }

    /// A beta or release candidate staged for the next start, not the
    /// person's Go back, goes once the channel is `stable`.
    fn dropPreRelease(self: *Installer) void {
        const status = self.readStatus();
        if (status.pending_back or !engine_release.isPreRelease(status.pending.slice())) return;
        const found = self.install() orelse return;
        if (!update_swap.dropPreRelease(std.heap.page_allocator, ioOf(self), found)) return;
        self.status = null;
        self.restart_after = false;
        self.say("zigame {s} will not go in: betas and release candidates are off.", .{status.pending.slice()});
    }

    fn wantsAuto(self: *Installer, state: *const State) bool {
        if (self.auto_started or !state.auto_install or state.choice != .on) return false;
        if (self.install() == null) return false;
        const newest = state.newest.slice();
        if (newest.len == 0 or !engine_release.validVersion(newest) or !update.isNewer(newest, self.current_version)) return false;
        const status = self.readStatus();
        // Gone back from (by itself or by the person): never brought back by
        // itself. Already waiting for the next start: nothing to download.
        return !std.mem.eql(u8, status.went_back_from.slice(), newest) and !std.mem.eql(u8, status.pending.slice(), newest);
    }

    fn finishDownload(self: *Installer) void {
        const staged = self.staged;
        self.status = null;
        self.work.store(@backingInt(Work.idle), .release);
        switch (staged.outcome) {
            .staged => {
                if (self.channel == .stable and engine_release.isPreRelease(staged.version.slice())) {
                    // Turned back to stable while it downloaded: it never
                    // goes in, and no restart puts it there.
                    self.dropPreRelease();
                } else if (self.restart_after) {
                    self.say("zigame {s} is downloaded and checked: restarting…", .{staged.version.slice()});
                    self.restartNow();
                } else {
                    self.say("zigame {s} is downloaded and checked: it goes in the next time zigame starts.", .{staged.version.slice()});
                }
            },
            .up_to_date => self.say("zigame {s} is the newest release with a download for this install.", .{self.current_version}),
            // The line is back to what it said before: the version is out.
            .cancelled => self.words_len = 0,
            else => self.say("zigame was not updated: {s}.", .{staged.outcome.describe()}),
        }
        log.info("update: {s}", .{@tagName(staged.outcome)});
    }

    /// The went-back line: the version on trial did not start twice, so the
    /// one before it opened. Null when there is nothing to say.
    pub fn wentBack(self: *Installer) ?update_swap.Status {
        if (self.start_line_done) return null;
        const status = self.readStatus();
        if (status.went_back_from.len == 0 or status.went_back_shown) return null;
        return status;
    }

    /// The start's own line, once: an update this start could not put in
    /// place and that the person must act on (an MSI update another zigame
    /// kept from installing; a swap that could not be put back). Null when
    /// there is nothing to say.
    pub fn startNote(self: *const Installer) ?[]const u8 {
        if (self.start_line_done) return null;
        const edge = self.edgeOf() orelse return null;
        return switch (edge.started.outcome) {
            .msi_gave_up => "zigame was not updated: another zigame stayed open. Close it, then Update and restart",
            .damaged => "An update was cut short and could not be put back: reinstall zigame",
            else => null,
        };
    }

    /// The went-back line was dismissed: it stays hidden.
    pub fn dismissWentBack(self: *Installer) void {
        self.start_line_done = true;
        const found = self.install() orelse return;
        update_swap.markWentBackShown(std.heap.page_allocator, ioOf(self), found);
        self.status = null;
    }

    /// The ops' door: `apply_engine_update` and `rollback_engine_update`.
    pub fn updater(self: *Installer) engine_update_ops.Updater {
        return .{ .context = self, .vtable = &updater_vtable };
    }

    const updater_vtable: engine_update_ops.Updater.VTable = .{ .apply = applyForAgent, .rollback = rollbackForAgent };

    fn applyForAgent(context: *anyopaque, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const self: *Installer = @ptrCast(@alignCast(context));
        const started = self.updateAndRestart();
        return answer(allocator, started, if (started) "the download started; the editor restarts into the new version once it is checked" else self.words());
    }

    fn rollbackForAgent(context: *anyopaque, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const self: *Installer = @ptrCast(@alignCast(context));
        const started = self.goBack();
        return answer(allocator, started, if (started) "the editor closes and the previous version starts" else self.words());
    }

    fn answer(allocator: std.mem.Allocator, started: bool, note: []const u8) error{OutOfMemory}![]u8 {
        return std.json.Stringify.valueAlloc(allocator, .{ .started = started, .note = note }, .{});
    }
};

/// The editor's one installer.
pub var installer: Installer = .{};

test {
    _ = @import("update_notice_tests.zig");
}
