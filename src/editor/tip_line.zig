//! **One quiet line over the composer**: an offer (`tips.zig`) with **Show me**,
//! which shows the feature where it is, and a cross. This file watches the chat
//! for the moments the offers wait for, asks the rule, and draws the line.
//!
//! It never comes while a turn runs, while anything waits for an answer
//! (`chat_waiting.zig`) or while the tour is up; at most one comes from when a
//! project is opened until it is closed; and sending the next message takes it
//! away. Showing one keeps its name in `editor.json`: it is not said again,
//! whatever was done with it. The one exception: the words that bring a tip are
//! often the last before Enter, so one that a message took away before it could be
//! read is back after that turn.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const motion = @import("motion.zig");
const theme_dvui = @import("theme_dvui.zig");
const mentions = @import("mentions.zig");
const tips = @import("tips.zig");
const tip_words = @import("tip_words.zig");
const tour_steps = @import("tour_steps.zig");
const feature_needs = @import("feature_needs.zig");
const chat_documents = @import("chat_documents.zig");
const chat_pane = @import("chat_pane.zig");
const chat_waiting = @import("chat_waiting.zig");

const ChatPane = chat_pane.ChatPane;

pub const line_tag = "tips.line";
pub const show_tag = "tips.show";
pub const close_tag = "tips.close";

/// What the chat keeps for the offers.
pub const Watch = struct {
    /// `editor.json`'s, handed in every frame by the shell; null while there is
    /// no place for a tip (the tour is up), and in a test that asks for none.
    state: ?*tips.State = null,
    happened: tips.Moments = .empty,
    /// The one on screen.
    shown: ?*const tips.Tip = null,
    /// When it came, and when it was last drawn (dvui's clock).
    since: i128 = 0,
    until: i128 = 0,
    /// It went before it could be read: it is said once more.
    unread: ?*const tips.Tip = null,
    repeated: bool = false,
    /// One was said since the project was opened.
    had: bool = false,
    /// The last turn made a model in Blender and was not taken back.
    made_model: bool = false,
    /// The words in the chat box, by a number that changes with them: since when
    /// they are the same, and whether they were looked at.
    words: u64 = 0,
    words_since: i128 = 0,
    words_read: bool = false,
    known: feature_needs.Known = .{},

    fn note(self: *Watch, moment: tips.Moment) void {
        self.happened.insert(moment);
    }

    fn show(self: *Watch, tip: *const tips.Tip) void {
        self.shown = tip;
        self.since = 0;
    }
};

/// A line that stood for less was not read: a tip is some fifteen words, beside
/// the message that is being written.
const reading_time: i128 = 8 * std.time.ns_per_s;

/// Words are read when nobody added to them for so long: "a character" may become
/// "a character select screen".
pub const resting_time: i128 = 1200 * std.time.ns_per_ms;

/// The tools an offer hangs on.
const Told = enum { run_tests, blender_export, publish };

/// What is read of their answers.
const Answer = struct {
    ok: bool = false,
    passed: u32 = 0,
    /// What `publish` built. That it is there is all it says of having worked.
    artefacts: []const std.json.Value = &.{},
};

/// A tool answered: `name` as the chat shows it. Only what it says went well
/// counts: a test run may have had no tests, and an export may say that it failed.
pub fn noteTool(self: *ChatPane, name: []const u8, content: []const u8, is_error: bool) void {
    if (is_error) return;
    const told = std.meta.stringToEnum(Told, name) orelse return;
    const parsed = std.json.parseFromSlice(Answer, self.allocator, chat_documents.resultText(content), .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    const answer = parsed.value;
    switch (told) {
        .run_tests => if (answer.ok and answer.passed > 0) self.tip_watch.note(.tests_passed),
        .blender_export => if (answer.ok) {
            self.tip_watch.made_model = true;
        },
        .publish => if (answer.artefacts.len > 0) self.tip_watch.note(.built),
    }
}

/// The person sent `words`.
pub fn noteWords(self: *ChatPane, words: []const u8) void {
    if (tip_words.asksForModel(words)) self.tip_watch.note(.model_asked);
}

/// A turn began.
pub fn noteStart(self: *ChatPane) void {
    const watch = &self.tip_watch;
    if (watch.shown != null and !watch.repeated and watch.until - watch.since < reading_time) watch.unread = watch.shown;
    watch.shown = null;
    watch.made_model = false;
}

/// A turn ended after `duration_ms`. One that ends with a question nobody answered
/// was not long: it waited.
pub fn noteEnd(self: *ChatPane, duration_ms: u64) void {
    if (duration_ms >= tips.long_turn_ms and !chat_waiting.unanswered(self)) self.tip_watch.note(.long_turn);
    if (self.history.rows.len >= tips.many_checkpoints) self.tip_watch.note(.ten_checkpoints);
}

/// The last turn was taken back.
pub fn noteUndo(self: *ChatPane) void {
    if (self.tip_watch.made_model) self.tip_watch.note(.model_undone);
    self.tip_watch.made_model = false;
}

/// The person's own `/test` passed.
pub fn noteTestsPassed(self: *ChatPane) void {
    self.tip_watch.note(.tests_passed);
}

/// The person built the game on the Publish sheet.
pub fn noteBuilt(self: *ChatPane) void {
    self.tip_watch.note(.built);
}

/// The words in the chat box, once they rest: do they ask for a model?
fn readWords(self: *ChatPane) void {
    const watch = &self.tip_watch;
    const words = std.mem.trim(u8, std.mem.sliceTo(&self.composer_buffer, 0), " \t\r\n");
    const now = dvui.frameTimeNS();
    const number = std.hash.Wyhash.hash(0, words);
    if (number != watch.words) {
        watch.words = number;
        watch.words_since = now;
        watch.words_read = false;
    }
    if (watch.words_read or now - watch.words_since < resting_time) return;
    watch.words_read = true;
    // A command is not for the agent.
    if (mentions.parseCommand(words) == null) noteWords(self, words);
}

/// Ask the rule, and keep what it chose.
fn raise(self: *ChatPane, state: *tips.State) void {
    const watch = &self.tip_watch;
    if (watch.unread) |tip| {
        watch.unread = null;
        watch.repeated = true;
        look(self);
        // The turn may have connected it, or the agent have asked about it.
        if (tips.isNews(tip, &watch.known)) watch.show(tip);
        return;
    }
    if (self.settings_store) |store| store.hearOthers();
    if (!state.on) return;
    look(self);
    const tip = tips.choose(watch.happened, state, &watch.known) orelse {
        // Nothing to say about these, and nothing to look at again next frame.
        watch.happened = .empty;
        return;
    };
    state.seen.add(tip.feature);
    watch.had = true;
    watch.show(tip);
}

/// What is connected here. Looks at a few files: only when there is something to
/// say.
fn look(self: *ChatPane) void {
    const known = &self.tip_watch.known;
    known.look(self.session);
    const agents = self.agentsHere();
    known.setAgent(agents.any, agents.claude_code);
}

/// The line, when there is one.
pub fn draw(self: *ChatPane) void {
    const watch = &self.tip_watch;
    const state = watch.state orelse return;
    if (!state.on) {
        watch.shown = null;
        return;
    }
    if (self.isBusy() or chat_waiting.standing(self)) return;
    if (watch.had) watch.happened = .empty else readWords(self);
    // The messages are walked over only when there is something to say.
    if (watch.shown == null and watch.unread == null and watch.happened.count() == 0) return;
    if (chat_waiting.unanswered(self)) return;
    if (watch.shown == null) raise(self, state);
    const tip = watch.shown orelse return;
    watch.until = dvui.frameTimeNS();
    if (watch.since == 0) watch.since = watch.until;
    const theme = ds.tokens.current;
    const fade = motion.fadeIn("tip_line", .menu);
    defer fade.restore();
    const line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
        .expand = .horizontal,
        .margin = .{ .h = layout.snap(theme.space_sm) },
        .tag = line_tag,
    });
    defer line.deinit();
    {
        // Packed from the right, first: the words wrap in the room that is left.
        const buttons = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_2xs) }, .{ .gravity_x = 1, .gravity_y = 0.5 });
        defer buttons.deinit();
        if (layout.button(@src(), "Show me", .outlined).tag(show_tag).gravityY(0.5).draw()) {
            if (tour_steps.find(tip.feature)) |feature| self.tour_requested = .{ .feature = feature };
            watch.shown = null;
        }
        if (ds.iconButton(@src(), "close_tip", ds.icons.x).tag(close_tag).variant(.ghost).size(.sm).gravityY(0.5).draw()) watch.shown = null;
    }
    theme_dvui.words(@src(), tip.text, .{
        .expand = .horizontal,
        .gravity_y = 0.5,
        .padding = .{},
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme.text_secondary },
    });
}

test {
    _ = @import("tip_line_tests.zig");
    _ = @import("tip_words.zig");
    _ = @import("chat_waiting.zig");
}
